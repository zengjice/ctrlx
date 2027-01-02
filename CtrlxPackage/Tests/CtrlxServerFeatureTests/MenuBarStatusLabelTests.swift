@testable import CtrlxCore
import AppKit
import ConcurrencyExtras
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import SwiftUI
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows
@testable import CtrlxServerRuntime
@testable import CtrlxServerFeature

@MainActor
@Suite(.serialized)
struct MenuBarStatusLabelTests {
    @Test("Viewing a workflow clears its Dock badge without clearing other attention", arguments: [false, true], [false, true])
    func viewedWorkflowUpdatesDockBadge(remoteHost: Bool, otherAttention: Bool) async throws {
        let badges = LockIsolated<[Int]>([])
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[DockIconService.self].setBadgeCount = { count in badges.withValue { $0.append(count) } }
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let fixture = Fixture(), remote = RoomStore()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-badge-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let hostID = UUID()
            let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID)
            let identity = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let instance = try #require(await store.reconcile([.init(pluginID: "codex", processID: 123, processRuntimeID: "123:start", workspacePane: identity, paneID: "%1", conversationID: "native", displayName: "Agent", workingDirectory: "/work", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)]).first)
            let node = AgentWorkflowNode(name: "Task", agentInstanceID: instance.id)
            let definition = try await store.saveDefinition(.init(name: "Work", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id), expectedRevision: nil)
            let started = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let run = try await store.update(runID: started.id) { $0.pause(reason: "Agent interrupted") }
            let event = try #require(await store.snapshot().notifications?[run.id])
            var workflowPane = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .idle), workspaceIdentity: identity)
            workflowPane.workflow = .init(run: run, hostID: hostID, needsAttention: event.needsAttention)
            let extra = otherAttention ? [pane("%2")] : []
            if remoteHost {
                remote.handleStateUpdate(.init(pairId: "remote", paneStates: Dictionary(uniqueKeysWithValues: ([workflowPane] + extra).map { ($0.paneId, $0) })))
            } else {
                fixture.manager.setPaneStatesForPreview([workflowPane] + extra)
                #expect(try fixture.manager.applyWorkflowPresentation([identity: #require(workflowPane.workflow)]))
            }
            let hosting = NSHostingView(rootView: MenuBarStatusLabel(windowManager: fixture.manager, remoteStore: remote, dashboard: fixture.dashboard))
            let window = makeWindow(hosting)
            defer { window.close() }
            let remaining = otherAttention ? 1 : 0
            try await expectLabel(hosting, pending: remaining + 1, lowQuota: 0)
            #expect(badges.value.last == remaining + 1)
            try await store.acknowledgeNotification(runID: run.id, eventID: event.id)
            let archive = try await store.snapshot()
            let statuses = AgentWorkflowPaneStatus.presentations(runs: archive.runs, hostID: hostID, attentionRunIDs: Set(archive.notifications?.values.filter(\.needsAttention).map { $0.target.runID } ?? []))
            if remoteHost {
                workflowPane.workflow = statuses[identity]
                remote.handleStateUpdate(.init(pairId: "remote", paneStates: Dictionary(uniqueKeysWithValues: ([workflowPane] + extra).map { ($0.paneId, $0) })))
            } else {
                #expect(fixture.manager.applyWorkflowPresentation(statuses))
            }
            try await expectLabel(hosting, pending: remaining, lowQuota: 0)
            #expect(badges.value.last == remaining)
            #expect(try await store.snapshot().runs.first == run)
        }
    }

    @Test("Unread workflow completion appears in app bell and Dock badge until viewed", arguments: [false, true])
    func unreadWorkflowCompletionSurfacesInBellAndClearsWhenViewed(remoteHost: Bool) async throws {
        let badges = LockIsolated<[Int]>([])
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[DockIconService.self].setBadgeCount = { count in badges.withValue { $0.append(count) } }
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let fixture = Fixture(), remote = RoomStore()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-workflow-complete-badge-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let hostID = UUID()
            let store = AgentWorkflowStore(fileURL: directory.appendingPathComponent("ledger.json"), hostID: hostID)
            let identity = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let instance = try #require(await store.reconcile([.init(pluginID: "codex", processID: 123, processRuntimeID: "123:start", workspacePane: identity, paneID: "%1", conversationID: "native", displayName: "Agent", workingDirectory: "/work", capabilities: .init(maximumInputBytes: 100_000), readiness: .ready)]).first)
            let node = AgentWorkflowNode(name: "Deliver", content: .init(text: "Done"))
            let definition = try await store.saveDefinition(.init(name: "Bugfix", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id), expectedRevision: nil)
            let started = try await store.start(definitionID: definition.id, expectedRevision: definition.revision, requestID: UUID(), now: Date(), authorizationExpiresAt: Date().addingTimeInterval(3_600), startRoomID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
            let completed = try await store.update(runID: started.id) { execution in
                _ = try execution.prepareInvocation(nodeID: node.id, now: Date())
            }
            #expect(completed.status == .completed)
            let archive = try await store.snapshot()
            let event = try #require(archive.notifications?[completed.id])
            #expect(event.kind == .completed && event.viewedAt == nil && event.isUnreadCompletion && !event.needsAttention)
            #expect(archive.unreadCompletedAlerts.map(\.target) == [event.target])

            let statuses = AgentWorkflowPaneStatus.presentations(
                runs: archive.runs,
                hostID: hostID,
                attentionRunIDs: archive.runLevelAttentionRunIDs
            )
            let idlePane = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .idle), workspaceIdentity: identity)
            if remoteHost {
                remote.handleStateUpdate(.init(
                    pairId: "remote",
                    paneStates: ["%1": idlePane],
                    unreadCompletedWorkflows: archive.unreadCompletedAlerts
                ))
            } else {
                fixture.manager.setPaneStatesForPreview([idlePane])
                #expect(fixture.manager.applyWorkflowPresentation(statuses, completedAlerts: archive.unreadCompletedAlerts))
                #expect(fixture.manager.pendingCountDecrease() == nil)
            }

            let hosting = NSHostingView(rootView: MenuBarStatusLabel(windowManager: fixture.manager, remoteStore: remote, dashboard: fixture.dashboard))
            let window = makeWindow(hosting)
            defer { window.close() }
            try await expectLabel(hosting, pending: 1, lowQuota: 0)
            #expect(badges.value.last == 1)

            let items: [PendingAttentionItem]
            if remoteHost {
                let host = PairedHost(id: "remote", hostName: "office", username: "dev", partnerPublicKey: "k", partnerPublicKeyId: "id")
                items = PendingAttentionItem.items(
                    hosts: [host],
                    paneStates: remote.paneStates,
                    catalogs: remote.workspaceCatalogsByHost,
                    completedWorkflows: remote.unreadCompletedWorkflowsByHost
                )
            } else {
                #expect(fixture.manager.pendingAttentionSummary == PendingAttentionSummary(count: 1, hasQuestions: false))
                items = PendingAttentionItem.items(
                    pairID: "local",
                    hostName: "This Mac",
                    panes: Array(fixture.manager.presentedPaneStates.values),
                    completedWorkflows: fixture.manager.unreadCompletedWorkflows
                ) { _ in instance.agentID }
            }
            #expect(items.count == 1)
            #expect(items.first?.status == .completed)
            #expect(items.first?.tabName == "Bugfix")
            #expect(items.first?.sessionName == "Workflow · 1 round")
            #expect(items.first?.workflow == event.target)
            #expect(PendingAttentionItem.directTarget(in: items, connectedHostIDs: [remoteHost ? "remote" : "local"])?.workflow == event.target)

            try await store.acknowledgeNotification(runID: completed.id, eventID: event.id)
            let acknowledged = try await store.snapshot()
            #expect(acknowledged.unreadCompletedAlerts.isEmpty)
            let clearedStatuses = AgentWorkflowPaneStatus.presentations(
                runs: acknowledged.runs,
                hostID: hostID,
                attentionRunIDs: acknowledged.runLevelAttentionRunIDs
            )
            if remoteHost {
                remote.handleStateUpdate(.init(pairId: "remote", paneStates: ["%1": idlePane], unreadCompletedWorkflows: nil))
            } else {
                #expect(fixture.manager.applyWorkflowPresentation(clearedStatuses, completedAlerts: acknowledged.unreadCompletedAlerts))
                #expect(fixture.manager.pendingCountDecrease() == 0)
            }
            try await expectLabel(hosting, pending: 0, lowQuota: 0)
            #expect(badges.value.last == 0)
        }
    }

    @Test("Status bar menu surfaces local and remote unread workflow completions and opens their runs")
    func statusBarMenuSurfacesUnreadCompletedWorkflowsAndNavigates() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data(), stderr: Data()) }
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[DockIconService.self].setBadgeCount = { _ in }
            $0[DashboardNotificationClient.self].notify = { _ in }
        } operation: {
            _ = NSApplication.shared
            let coordinator = AppCoordinator()
            let remoteHost = PairedHost(id: "remote-office", hostName: "office", username: "dev", partnerPublicKey: "k", partnerPublicKeyId: "id")
            coordinator.settings.addHostPairing(remoteHost)
            let remoteStore = RoomStore()
            coordinator.remoteRoomStore = remoteStore
            let controller = MacStatusBarController(coordinator: coordinator, ipaFiles: IPAFileIntegration())
            defer { controller.stop() }

            let localAlert = AgentWorkflowCompletedAlert(
                target: .init(hostID: UUID(), runID: UUID(), eventID: UUID()),
                name: "Local Release",
                round: 1,
                completedAt: Date(timeIntervalSince1970: 1_792_000_200)
            )
            let remoteAlert = AgentWorkflowCompletedAlert(
                target: .init(hostID: UUID(), runID: UUID(), eventID: UUID()),
                name: "Remote Bugfix",
                round: 2,
                completedAt: Date(timeIntervalSince1970: 1_792_000_100)
            )
            #expect(coordinator.windowManager.applyWorkflowPresentation([:], completedAlerts: [localAlert]))
            remoteStore.handleStateUpdate(.init(pairId: remoteHost.id, paneStates: [:], unreadCompletedWorkflows: [remoteAlert]))

            controller.menuNeedsUpdate(controller.installedMenu)
            let titles = controller.installedMenu.items.map(\.title)
            #expect(titles.contains("Local Release · Completed"))
            #expect(titles.contains("Remote Bugfix · Completed · office"))

            let remoteItem = try #require(controller.installedMenu.items.first { $0.title == "Remote Bugfix · Completed · office" })
            let target = try #require(remoteItem.target as? NSObject)
            let action = try #require(remoteItem.action)
            _ = target.perform(action, with: remoteItem)
            #expect(coordinator.workflowNavigation.path == [
                .host(remoteHost.id),
                .run(route: remoteHost.id, hostID: remoteAlert.target.hostID, id: remoteAlert.target.runID),
            ])

            #expect(coordinator.windowManager.applyWorkflowPresentation([:], completedAlerts: []))
            remoteStore.handleStateUpdate(.init(pairId: remoteHost.id, paneStates: [:], unreadCompletedWorkflows: nil))
            controller.menuNeedsUpdate(controller.installedMenu)
            let clearedTitles = controller.installedMenu.items.map(\.title)
            #expect(!clearedTitles.contains("Local Release · Completed"))
            #expect(!clearedTitles.contains("Remote Bugfix · Completed · office"))
        }
    }

    @Test("Remote unpair clears unread workflow completion alerts from Mac RoomStore, menu bar, and Dock badge")
    func remoteUnpairClearsUnreadWorkflowCompletionBadgeAndMenu() async throws {
        let badges = LockIsolated<[Int]>([])
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data(), stderr: Data()) }
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[DockIconService.self].setBadgeCount = { count in badges.withValue { $0.append(count) } }
            $0[DashboardNotificationClient.self].notify = { _ in }
        } operation: {
            _ = NSApplication.shared
            let coordinator = AppCoordinator()
            let remoteHost = PairedHost(id: "remote-office", hostName: "office", username: "dev", partnerPublicKey: "k", partnerPublicKeyId: "id")
            coordinator.settings.addHostPairing(remoteHost)
            let remoteStore = RoomStore()
            coordinator.remoteRoomStore = remoteStore
            let controller = MacStatusBarController(coordinator: coordinator, ipaFiles: IPAFileIntegration())
            defer { controller.stop() }

            let alert = AgentWorkflowCompletedAlert(
                target: .init(hostID: UUID(), runID: UUID(), eventID: UUID()),
                name: "Remote Bugfix",
                round: 1,
                completedAt: Date(timeIntervalSince1970: 1_792_000_100)
            )
            // Zero panes on the remote Host — only an unread completed workflow.
            remoteStore.handleStateUpdate(.init(pairId: remoteHost.id, paneStates: [:], unreadCompletedWorkflows: [alert]))
            controller.menuNeedsUpdate(controller.installedMenu)
            #expect(remoteStore.pendingSessionCount == 1)
            #expect(badges.value.last == 1)
            #expect(controller.installedMenu.items.map(\.title).contains("Remote Bugfix · Completed · office"))

            coordinator.handleRemoteHostUnpaired(remoteHost.id)
            controller.menuNeedsUpdate(controller.installedMenu)
            #expect(!coordinator.settings.pairedHosts.contains { $0.id == remoteHost.id })
            #expect(remoteStore.unreadCompletedWorkflowsByHost[remoteHost.id] == nil)
            #expect(remoteStore.unreadCompletedWorkflowCountByHost[remoteHost.id] == nil)
            #expect(remoteStore.pendingSessionCount == 0)
            #expect(badges.value.last == 0)
            #expect(!controller.installedMenu.items.map(\.title).contains("Remote Bugfix · Completed · office"))
        }
    }

    @Test("Status bar menu bounds completed workflow rows and routes overflow row to Host Workflows")
    func statusBarMenuBoundsCompletedWorkflowOverflow() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self].run = { _, _, _, _ in .init(exitCode: 0, stdout: Data(), stderr: Data()) }
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[DockIconService.self].setBadgeCount = { _ in }
            $0[DashboardNotificationClient.self].notify = { _ in }
        } operation: {
            _ = NSApplication.shared
            let coordinator = AppCoordinator()
            let remoteHost = PairedHost(id: "remote-office", hostName: "office", username: "dev", partnerPublicKey: "k", partnerPublicKeyId: "id")
            coordinator.settings.addHostPairing(remoteHost)
            let remoteStore = RoomStore()
            coordinator.remoteRoomStore = remoteStore
            let controller = MacStatusBarController(coordinator: coordinator, ipaFiles: IPAFileIntegration())
            defer { controller.stop() }

            let hostID = UUID()
            let localAlerts = (0..<45).map { idx in
                AgentWorkflowCompletedAlert(
                    target: .init(hostID: hostID, runID: UUID(), eventID: UUID()),
                    name: "Local Flow \(idx)",
                    round: 1,
                    completedAt: Date(timeIntervalSince1970: 1_792_000_000 + Double(idx))
                )
            }
            let remoteVisible = [
                AgentWorkflowCompletedAlert(
                    target: .init(hostID: UUID(), runID: UUID(), eventID: UUID()),
                    name: "Remote Latest",
                    round: 2,
                    completedAt: Date(timeIntervalSince1970: 1_792_000_500)
                ),
            ]
            #expect(coordinator.windowManager.applyWorkflowPresentation([:], completedAlerts: localAlerts))
            remoteStore.handleStateUpdate(.init(
                pairId: remoteHost.id,
                paneStates: [:],
                unreadCompletedWorkflows: remoteVisible,
                unreadCompletedWorkflowCount: 50
            ))

            controller.menuNeedsUpdate(controller.installedMenu)
            let titles = controller.installedMenu.items.map(\.title)
            #expect(titles.contains("+5 more completed workflows"))
            #expect(titles.contains("+49 more completed workflows · office"))
            #expect(coordinator.windowManager.pendingSessionCount == 45)
            #expect(remoteStore.pendingSessionCount == 50)

            let overflowItem = try #require(controller.installedMenu.items.first { $0.title == "+49 more completed workflows · office" })
            let target = try #require(overflowItem.target as? NSObject)
            let action = try #require(overflowItem.action)
            _ = target.perform(action, with: overflowItem)
            #expect(coordinator.workflowNavigation.path == [.host(remoteHost.id)])
        }
    }

    @Test("Awaiting workflow step reply counts only the waiting Agent pane and marks questions")
    func awaitingWorkflowReplyCountsWaitingAgentPane() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[DockIconService.self].setBadgeCount = { _ in }
        } operation: {
            let fixture = Fixture()
            let hostID = UUID()
            let devIdentity = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let reviewIdentity = WorkspacePaneIdentity(serverID: "server", sessionID: UUID(), windowID: UUID(), paneID: UUID())
            let dev = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "r1",
                workspacePane: devIdentity, paneID: "%1", conversationID: "c1", displayName: "Dev",
                workingDirectory: "/work", capabilities: nil, readiness: .ready
            )
            let review = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 2, processRuntimeID: "r2",
                workspacePane: reviewIdentity, paneID: "%2", conversationID: "c2", displayName: "Review",
                workingDirectory: "/work", capabilities: nil, readiness: .ready
            )
            let node = AgentWorkflowNode(name: "Initial development", agentInstanceID: dev.id, completion: .explicit)
            var run = AgentWorkflowRun(
                definition: .init(name: "Dev", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
                instances: [dev, review], createdAt: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600)
            )
            let callID = UUID()
            var call = AgentWorkflowInvocation(
                id: callID, nodeID: node.id, round: 1,
                delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: dev.id, sources: [], input: .init()),
                createdAt: .now
            )
            call.instance = dev
            call.status = .running
            call.nativeTurnID = "t1"
            var turn = AgentWorkflowStepTurn(id: "t1", transcriptPath: "/mock", prompt: "Fix")
            turn.stopped = true
            call.stepTurn = turn
            run.invocations = [call]

            let statuses = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: hostID, attentionRunIDs: [])
            let devPane = PaneState(paneId: "%1", sessionName: "work", agentSession: .init(paneId: "%1", state: .idle), workspaceIdentity: devIdentity)
            let reviewPane = PaneState(paneId: "%2", sessionName: "work", agentSession: .init(paneId: "%2", state: .idle), workspaceIdentity: reviewIdentity)
            fixture.manager.setPaneStatesForPreview([devPane, reviewPane])
            #expect(fixture.manager.applyWorkflowPresentation(statuses))
            #expect(fixture.manager.pendingAttentionSummary == PendingAttentionSummary(count: 1, hasQuestions: true))
            let items = PendingAttentionItem.items(
                pairID: "local", hostName: "This Mac",
                panes: Array(fixture.manager.presentedPaneStates.values)
            ) { pane in
                pane.workspaceIdentity.map { AgentID(hostID: hostID, paneID: $0.paneID) }
            }
            #expect(items.count == 1)
            #expect(items.first?.id.paneId == "%1")
            #expect(items.first?.status == .reply)
            #expect(items.first?.workflow == nil)
            #expect(PendingAttentionItem.directTarget(in: items, connectedHostIDs: ["local"])?.agentID == dev.agentID)
        }
    }

    @Test("R1: Local presented pane state carries awaiting workflow banner and tab question attention")
    func localPresentedPaneStateCarriesWorkflowBannerAndTabAttention() async throws {
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[DockIconService.self].setBadgeCount = { _ in }
        } operation: {
            let fixture = Fixture()
            let hostID = UUID()
            let sessionID = UUID()
            let windowID = UUID()
            let devIdentity = WorkspacePaneIdentity(serverID: "server", sessionID: sessionID, windowID: windowID, paneID: UUID())
            let splitIdentity = WorkspacePaneIdentity(serverID: "server", sessionID: sessionID, windowID: windowID, paneID: UUID())
            let dev = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "r1",
                workspacePane: devIdentity, paneID: "%1", conversationID: "c1", displayName: "Dev",
                workingDirectory: "/work", capabilities: nil, readiness: .ready
            )
            let node = AgentWorkflowNode(name: "Initial development", agentInstanceID: dev.id, completion: .explicit)
            var run = AgentWorkflowRun(
                definition: .init(name: "Dev", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
                instances: [dev], createdAt: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600)
            )
            let callID = UUID()
            var call = AgentWorkflowInvocation(
                id: callID, nodeID: node.id, round: 1,
                delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: dev.id, sources: [], input: .init()),
                createdAt: .now
            )
            call.instance = dev
            call.status = .running
            call.nativeTurnID = "t1"
            var turn = AgentWorkflowStepTurn(id: "t1", transcriptPath: "/mock", prompt: "Fix")
            turn.stopped = true
            call.stepTurn = turn
            run.invocations = [call]

            var devPane = PaneState(paneId: "%1", sessionName: "work", windowIndex: 0, paneIndex: 0, agentSession: .init(paneId: "%1", state: .doneWorking(summary: "Question")), workspaceIdentity: devIdentity)
            let splitPane = PaneState(paneId: "%2", sessionName: "work", windowIndex: 0, paneIndex: 1, agentSession: .init(paneId: "%2", state: .idle), workspaceIdentity: splitIdentity)
            fixture.manager.setPaneStatesForPreview([devPane, splitPane])
            let statuses = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: hostID, attentionRunIDs: [])
            #expect(fixture.manager.applyWorkflowPresentation(statuses))

            // Raw paneStates omits workflow, while presentedPaneState attaches it for local banners and tab badges.
            #expect(fixture.manager.paneStates["%1"]?.workflow == nil)
            let presentedBeforeRead = try #require(fixture.manager.presentedPaneState(for: "%1"))
            let bannerStatus = try #require(presentedBeforeRead.workflow)
            #expect(bannerStatus.awaitingStepCompletion == true && AgentWorkflowContinuationBanner.shouldDisplay(for: bannerStatus))
            let presentedSplit = [devPane, splitPane].map(fixture.manager.presentedPaneState)
            #expect(AgentAttention(panes: presentedSplit) == .question)

            // After the user views the tab (doneWorking -> idle), local banner and tab question badge stay visible.
            devPane.agentSession?.markHandled()
            fixture.manager.setPaneStatesForPreview([devPane, splitPane])
            let presentedAfterRead = try #require(fixture.manager.presentedPaneState(for: "%1"))
            #expect(presentedAfterRead.agentSession?.state == .idle)
            #expect(presentedAfterRead.workflow.map(AgentWorkflowContinuationBanner.shouldDisplay(for:)) == true)
            let presentedSplitAfterRead = try [presentedAfterRead, #require(fixture.manager.presentedPaneState(for: "%2"))]
            #expect(AgentAttention(panes: presentedSplitAfterRead) == .question)

            // Next turn clears awaitingStepCompletion and removes both banner and tab question badge.
            call.stepTurn?.stopped = false
            run.invocations = [call]
            let resumed = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: hostID, attentionRunIDs: [])
            #expect(fixture.manager.applyWorkflowPresentation(resumed))
            let presentedAfterReply = try #require(fixture.manager.presentedPaneState(for: "%1"))
            #expect(presentedAfterReply.workflow.map(AgentWorkflowContinuationBanner.shouldDisplay(for:)) == false)
            #expect(AgentAttention(panes: [presentedAfterReply]) == nil)
        }
    }

    @Test("R3: Status bar menu lists awaiting workflow pane even after its Agent process exits", arguments: [false, true])
    func statusBarMenuListsAwaitingWorkflowPaneAfterAgentExit(hasIdleSiblingAgent: Bool) async throws {
        let hostID = UUID()
        let sessionID = UUID()
        let devIdentity = WorkspacePaneIdentity(serverID: "1:1", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let siblingIdentity = WorkspacePaneIdentity(serverID: "1:1", sessionID: sessionID, windowID: UUID(), paneID: UUID())
        let sep = String(PaneInfo.fieldSeparator)
        let devRow = ["%1", "work", "0", "0", "zsh", "/repo", "80", "24", "1", "", "", "workflow dev", "1", "", "", "", "@1", "1:1", sessionID.uuidString, devIdentity.windowID.uuidString, devIdentity.paneID.uuidString, "$1", "", ""].joined(separator: sep)
        let siblingRow = ["%2", "work", "1", "0", "zsh", "/repo", "80", "24", "0", "", "", "workflow review", "0", "", "", "", "@2", "1:1", sessionID.uuidString, siblingIdentity.windowID.uuidString, siblingIdentity.paneID.uuidString, "$1", "", ""].joined(separator: sep)
        let tmuxOutput = hasIdleSiblingAgent ? "\(devRow)\n\(siblingRow)" : devRow

        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self].run = { _, arguments, _, _ in
                .init(exitCode: 0, stdout: Data((arguments.contains("list-panes") ? tmuxOutput : "").utf8), stderr: Data())
            }
            $0[LoginItemService.self] = .previewValue
            $0[SimulatorSystemClient.self] = SimulatorSystemClient()
            $0[DockIconService.self].setBadgeCount = { _ in }
            $0[DashboardNotificationClient.self].notify = { _ in }
        } operation: {
            _ = NSApplication.shared
            let coordinator = AppCoordinator()
            let controller = MacStatusBarController(coordinator: coordinator, ipaFiles: IPAFileIntegration())
            defer { controller.stop() }
            await coordinator.tmuxService.refreshPanes()

            let dev = AgentWorkflowInstance(
                hostID: hostID, pluginID: "codex", processID: 1, processRuntimeID: "r1",
                workspacePane: devIdentity, paneID: "%1", conversationID: "c1", displayName: "Dev",
                workingDirectory: "/work", capabilities: nil, readiness: .ready
            )
            let node = AgentWorkflowNode(name: "Initial development", agentInstanceID: dev.id, completion: .explicit)
            var run = AgentWorkflowRun(
                definition: .init(name: "ctrlx workflow dev", hostID: hostID, nodes: [node], edges: [], entryNodeID: node.id),
                instances: [dev], createdAt: .now, authorizationExpiresAt: .now.addingTimeInterval(3_600)
            )
            let callID = UUID()
            var call = AgentWorkflowInvocation(
                id: callID, nodeID: node.id, round: 1,
                delivery: .init(runID: run.id, round: 1, invocationID: callID, toAgentID: dev.id, sources: [], input: .init()),
                createdAt: .now
            )
            call.instance = dev
            call.status = .running
            call.nativeTurnID = "t1"
            var turn = AgentWorkflowStepTurn(id: "t1", transcriptPath: "/mock", prompt: "Fix")
            turn.stopped = true
            call.stepTurn = turn
            run.invocations = [call]

            var panes = [
                PaneState(paneId: "%1", sessionName: "work", windowIndex: 0, tmuxWindowId: "@1", windowName: "workflow dev", agentSession: .init(paneId: "%1", state: .idle), workspaceIdentity: devIdentity),
            ]
            if hasIdleSiblingAgent {
                panes.append(PaneState(paneId: "%2", sessionName: "work", windowIndex: 1, tmuxWindowId: "@2", windowName: "workflow review", agentSession: .init(paneId: "%2", state: .idle), workspaceIdentity: siblingIdentity))
            }
            coordinator.windowManager.setPaneStatesForPreview(panes)
            let statuses = AgentWorkflowPaneStatus.presentations(runs: [run], hostID: hostID, attentionRunIDs: [])
            #expect(coordinator.windowManager.applyWorkflowPresentation(statuses))

            func waitingItems(in menu: NSMenu) -> [NSMenuItem] {
                var items: [NSMenuItem] = []
                for item in menu.items.dropFirst() {
                    if item.isSeparatorItem {
                        break
                    }
                    items.append(item)
                }
                return items
            }

            let menu = NSMenu()
            controller.menuNeedsUpdate(menu)
            #expect(coordinator.windowManager.pendingSessionCount == 1)
            #expect(waitingItems(in: menu).count == 1)

            // Agent process exits while the tmux pane and awaiting workflow status remain.
            #expect(coordinator.windowManager.endAgentSession(forPane: "%1"))
            #expect(coordinator.windowManager.pendingSessionCount == 1)
            controller.menuNeedsUpdate(menu)
            let exitedRows = waitingItems(in: menu)
            #expect(exitedRows.count == 1)
            let row = try #require(exitedRows.first)
            #expect(row.isEnabled && row.title.contains("work"))
            if let action = row.action, let target = row.target {
                _ = target.perform(action, with: row)
            }
            #expect(coordinator.pendingMenuBarSelection == .local(paneId: "%1"))

            // Restoring the Agent session keeps badge and menu row count aligned at 1.
            coordinator.windowManager.setPaneStatesForPreview(panes)
            controller.menuNeedsUpdate(menu)
            #expect(coordinator.windowManager.pendingSessionCount == 1)
            #expect(waitingItems(in: menu).count == 1)

            // Remote Host parity: exited Agent pane awaiting workflow step reply still renders a menu row.
            _ = coordinator.windowManager.applyWorkflowPresentation([:])
            let remoteStore = RoomStore()
            let remoteHost = PairedHost(id: "office", hostName: "Office", username: "dev", partnerPublicKey: "", partnerPublicKeyId: "")
            coordinator.settings.addHostPairing(remoteHost)
            coordinator.remoteRoomStore = remoteStore
            var remoteDev = PaneState(paneId: "%1", sessionName: "remote-work", windowIndex: 0, tmuxWindowId: "@1", windowName: "workflow dev", agentSession: nil, workspaceIdentity: devIdentity)
            remoteDev.workflow = statuses[devIdentity]
            var remotePanes: [String: PaneState] = ["%1": remoteDev]
            if hasIdleSiblingAgent {
                remotePanes["%2"] = PaneState(paneId: "%2", sessionName: "remote-work", windowIndex: 1, tmuxWindowId: "@2", windowName: "workflow review", agentSession: .init(paneId: "%2", state: .idle), workspaceIdentity: siblingIdentity)
            }
            remoteStore.handleStateUpdate(.init(pairId: remoteHost.id, paneStates: remotePanes))
            controller.menuNeedsUpdate(menu)
            let remoteRows = waitingItems(in: menu)
            #expect(remoteStore.pendingAttentionSummary(for: [remoteHost.id]) == PendingAttentionSummary(count: 1, hasQuestions: true))
            #expect(remoteRows.count == 1)
            let remoteRow = try #require(remoteRows.first)
            #expect(remoteRow.title.contains("remote-work"))
            if let action = remoteRow.action, let target = remoteRow.target {
                _ = target.perform(action, with: remoteRow)
            }
            #expect(coordinator.pendingMenuBarSelection == .remote(hostId: remoteHost.id, hostName: remoteHost.displayName, paneId: "%1"))
        }
    }

    @Test("Attention, manual overrides and quotas update without rebuilding the parent", arguments: [false, true])
    func liveStatus(hasRemoteStore: Bool) async throws {
        let badges = LockIsolated<[Int]>([])
        try await withDependencies {
            $0[PreferencesService.self] = .inMemory()
            $0[SecretsService.self] = .inMemory()
            $0[ProcessRunner.self] = .previewValue
            $0[LoginItemService.self] = .previewValue
            $0[DockIconService.self].setBadgeCount = { count in badges.withValue { $0.append(count) } }
            $0[DashboardNotificationClient.self].notify = { _ in }
        } operation: {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let fixture = Fixture()
            let remote = hasRemoteStore ? RoomStore() : nil
            let renders = LockIsolated(0)
            let host = NSHostingView(rootView: ParentProbe(fixture: fixture, remote: remote, renders: renders))
            let window = makeWindow(host)
            defer { window.close() }

            try await expectLabel(host, pending: 0, lowQuota: 0)
            #expect(badges.value == [0])
            let initialRenders = renders.value

            // Agent attention is counted per pane, including siblings in one session.
            fixture.manager.setPaneStatesForPreview([pane("%1"), pane("%2")])
            try await expectLabel(host, pending: 2, lowQuota: 0)
            if let remote {
                // Both Hosts reuse the local session name and pane number.
                for hostID in ["A", "B"] {
                    remote.handleStateUpdate(.init(pairId: hostID, paneStates: ["%1": pane("%1")]))
                }
                try await expectLabel(host, pending: 4, lowQuota: 0)
            }
            let remoteCount = hasRemoteStore ? 2 : 0
            fixture.manager.setCLISessionState(.idle, forSession: "work")
            try await expectLabel(host, pending: remoteCount, lowQuota: 0)

            await fixture.dashboard.refresh([quotaEndpoint(used: 95)])
            try await expectLabel(host, pending: remoteCount, lowQuota: 1)
            let writesBeforeChurn = badges.value
            for index in 0..<20 {
                fixture.manager.updateTerminalTitle(paneId: "%1", title: "Title \(index)")
                if let remote {
                    var updated = pane("%1")
                    updated.progress = .normal(index)
                    remote.handleStateUpdate(.init(pairId: "A", paneStates: ["%1": updated]))
                }
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            try await expectLabel(host, pending: remoteCount, lowQuota: 1)
            #expect(badges.value == writesBeforeChurn)
            #expect(renders.value == initialRenders)

            await fixture.dashboard.refresh([])
            try await expectLabel(host, pending: remoteCount, lowQuota: 0)
            if let remote {
                for hostID in ["A", "B"] {
                    remote.handleStateUpdate(.init(pairId: hostID, paneStates: [:]))
                }
                try await expectLabel(host, pending: 0, lowQuota: 0)
            }
            #expect(badges.value.last == 0)
            #expect(renders.value == initialRenders)
        }
    }

    private func pane(_ id: String) -> PaneState {
        PaneState(paneId: id, sessionName: "work", agentSession: .init(paneId: id, state: .doneWorking(summary: nil)))
    }

    private func quotaEndpoint(used: Double) -> DashboardEndpoint {
        .init(host: .init(id: "local", name: "This Mac", isConnected: true, isSupported: true)) {
            let now = Date()
            return .init(hostID: UUID(), generatedAt: now, timeZoneIdentifier: "UTC", accounts: [
                .init(
                    id: "default", pluginID: "codex", providerName: "Codex", label: "Personal", configurationLabel: "Default",
                    identity: .init(providerID: "codex", accountID: "person", workspaceID: "personal", poolID: "codex"),
                    authentication: .signedIn, availability: .available, quotaObservedAt: now,
                    windows: [.init(id: "week", title: "7 days", usedPercent: used)]
                ),
            ])
        }
    }

    private func makeWindow(_ view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: .init(x: -10_000, y: -10_000, width: 250, height: 40),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return window
    }

    private func expectLabel(_ host: NSView, pending: Int, lowQuota: Int) async throws {
        let label = "CtrlX · \(pending) need attention · \(lowQuota) accounts low on quota"
        var observed: Set<String> = []
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            var queue: [Any] = [host]
            var visited: Set<ObjectIdentifier> = []
            while !queue.isEmpty {
                guard let node = queue.removeFirst() as? NSObject, visited.insert(ObjectIdentifier(node)).inserted else { continue }
                if let value = attribute("accessibilityLabel", from: node) as? String {
                    observed.insert(value)
                    if value == label {
                        return
                    }
                }
                queue += attribute("accessibilityChildren", from: node) as? [Any] ?? []
                if let view = node as? NSView {
                    queue += view.subviews
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "MenuBarStatusLabelTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Missing menu-bar label: \(label); observed: \(observed.sorted())",
        ])
    }

    private func attribute(_ name: String, from node: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        guard node.responds(to: selector) else { return nil }
        return node.perform(selector)?.takeUnretainedValue()
    }
}

@MainActor
private struct Fixture {
    let manager: MirrorWindowManager
    let dashboard = DashboardStore()

    init() {
        let tmux = TmuxService()
        let streams = PaneStreamManager(tmuxService: tmux, controlClientManager: TmuxControlClientManager())
        self.manager = MirrorWindowManager(
            settings: AppSettings(), tmuxService: tmux, paneStreamManager: streams,
            editorSessionManager: EditorSessionManager()
        )
    }
}

private struct ParentProbe: View {
    let fixture: Fixture
    let remote: RoomStore?
    let renders: LockIsolated<Int>

    var body: some View {
        let _ = renders.withValue { $0 += 1 }
        MenuBarStatusLabel(windowManager: fixture.manager, remoteStore: remote, dashboard: fixture.dashboard)
    }
}

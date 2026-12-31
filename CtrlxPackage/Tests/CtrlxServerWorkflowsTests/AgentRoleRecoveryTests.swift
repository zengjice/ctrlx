import CtrlxServerWorkflowsTestSupport
@testable import CtrlxCore
import ConcurrencyExtras
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

@MainActor
struct AgentRoleRecoveryTests {
    @Test(arguments: ["codex", "claude-code"], [false, true])
    func explicitRestoreUsesNewPaneAndReconcilesLostReply(plugin: String, loseReply: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        let oldID = AgentID(hostID: f.hostID, paneID: UUID())
        let conversation = UUID().uuidString
        let descriptor = AgentResumeDescriptor(pluginID: plugin, sessionID: conversation, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: true)
        let recovery = AgentRoleRecovery(file: f.root.appendingPathComponent("resume.json"), paneExists: { _ in false }, launch: { id, saved in
            try await MainActor.run {
                let pane = try f.create(id, pluginID: saved.pluginID, title: "Restored", directory: saved.projectPath)
                f.observations[f.observations.count - 1].conversationID = saved.sessionID
                if loseReply {
                    throw AgentWorkflowError("Lost reply")
                }
                return pane
            }
        }, locate: { id in await f.launches[id] }, inspect: { pane, _ in
            try await f.catalog.snapshot(refresh: true).first { $0.workspacePane.isSamePane(as: pane) }
        })
        try await recovery.capture(oldID, descriptor: descriptor, invalidated: false)
        #expect(f.launches.isEmpty)
        if loseReply {
            await #expect(throws: AgentWorkflowError.self) { try await recovery.restore(oldID) }
        }
        let result = try await recovery.restore(oldID)
        let again = try await recovery.restore(oldID)
        #expect(result.agentID != oldID && result.conversationID == conversation)
        #expect(again.agentID == result.agentID && f.launches.count == 1)
        #expect(try await recovery.entry(oldID)?.descriptor == descriptor)
        try await f.cleanup()
    }

    @Test
    func retainedRuntimeEvidenceSurvivesCloseCaptureAndInvalidation() async throws {
        let f = try await AgentInteractionTestSupport()
        let id = AgentID(hostID: f.hostID, paneID: UUID())
        var state = PaneState(paneId: "%1", currentPath: f.root.path, agentSession: .init(paneId: "%1", pluginID: "codex"))
        let conversation = UUID().uuidString
        state.claudeSessionID = conversation
        state.currentPath = f.root.path
        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "123", runtimeID: "runtime-one")
        let recovery = AgentRoleRecovery(file: f.root.appendingPathComponent("resume.json"), paneExists: { _ in false }, launch: { _, _ in throw CancellationError() }, locate: { _ in nil }, inspect: { _, _ in nil })
        try await recovery.capture(id, descriptor: .init(pluginID: "codex", sessionID: conversation, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: true), identity: identity, invalidated: false)
        #expect(try await recovery.entry(id)?.identity == identity)
        try await recovery.capture(id, descriptor: nil, invalidated: true)
        #expect(try await recovery.entry(id)?.identity == nil)
        #expect(try await recovery.entry(id)?.descriptor == nil)
        try await f.cleanup()
    }

    @Test(arguments: [false, true])
    func livePaneOrUnavailableInspectionNeverCreatesAnotherAgent(unavailable: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        let id = AgentID(hostID: f.hostID, paneID: UUID())
        let recovery = AgentRoleRecovery(file: f.root.appendingPathComponent("resume.json"), paneExists: { _ in
            if unavailable {
                throw AgentWorkflowError("Offline")
            }
            return true
        }, launch: { _, _ in Issue.record("Must not launch")
            throw CancellationError()
        }, locate: { _ in nil }, inspect: { _, _ in nil })
        await #expect(throws: AgentWorkflowError.self) { try await recovery.restore(id) }
        try await f.cleanup()
    }

    @Test
    func invalidatedConversationCannotFallBackToOldHistory() async throws {
        let f = try await AgentInteractionTestSupport()
        let id = AgentID(hostID: f.hostID, paneID: UUID())
        let recovery = AgentRoleRecovery(
            file: f.root.appendingPathComponent("resume.json"),
            paneExists: { _ in false },
            launch: { _, _ in Issue.record("Must not launch")
                throw CancellationError()
            },
            locate: { _ in nil },
            inspect: { _, _ in nil }
        )
        try await recovery.capture(id, descriptor: .init(pluginID: "codex", sessionID: UUID().uuidString, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: true), invalidated: false)
        try await recovery.capture(id, descriptor: nil, invalidated: true)
        await #expect(throws: AgentWorkflowError.self) { try await recovery.restore(id) }
        try await f.cleanup()
    }

    @Test
    func knownPrelaunchFailureCanBeRetriedWithoutChangingOriginalEvidence() async throws {
        let f = try await AgentInteractionTestSupport()
        let id = AgentID(hostID: f.hostID, paneID: UUID())
        let descriptor = AgentResumeDescriptor(pluginID: "codex", sessionID: UUID().uuidString, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: true)
        f.lostCreateReply = true
        let recovery = AgentRoleRecovery(file: f.root.appendingPathComponent("resume.json"), paneExists: { _ in false }, launch: { intent, saved in
            try await MainActor.run {
                if f.lostCreateReply {
                    f.lostCreateReply = false
                    throw AgentRoleRecovery.NotLaunched(reason: "History unavailable")
                }
                let pane = try f.create(intent, pluginID: saved.pluginID, title: "Restored", directory: saved.projectPath)
                f.observations[0].conversationID = saved.sessionID
                return pane
            }
        }, locate: { await f.launches[$0] }, inspect: { pane, _ in
            try await f.catalog.snapshot(refresh: true).first { $0.workspacePane.isSamePane(as: pane) }
        })
        try await recovery.capture(id, descriptor: descriptor, invalidated: false)
        await #expect(throws: AgentWorkflowError.self) { try await recovery.restore(id) }
        #expect(try await recovery.entry(id)?.intent?.attempted == false)
        #expect(f.launches.isEmpty)
        #expect(try await recovery.restore(id).conversationID == descriptor.sessionID)
        #expect(f.launches.count == 1)
        try await f.cleanup()
    }

    @Test
    func savedRoleTitleResolutionCoversBotsTasksAssociatedAndOrbie() {
        let hostID = UUID()
        let botAgentID = AgentID(hostID: hostID, paneID: UUID())
        let emptyBotAgentID = AgentID(hostID: hostID, paneID: UUID())
        let taskAgentID = AgentID(hostID: hostID, paneID: UUID())
        let literalResumeTaskID = AgentID(hostID: hostID, paneID: UUID())
        let associatedAgentID = AgentID(hostID: hostID, paneID: UUID())
        let orbieAgentID = AgentID(hostID: hostID, paneID: UUID())

        func binding(_ id: AgentID, displayName: String) -> AgentWorkflowInstance {
            let pane = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: id.paneID)
            return AgentWorkflowInstance(
                id: UUID(), hostID: hostID, pluginID: "codex", processID: 100, processRuntimeID: "rt",
                workspacePane: pane, paneID: "%1", conversationID: UUID().uuidString,
                displayName: displayName, workingDirectory: "/tmp", capabilities: nil, readiness: .ready
            )
        }

        var bot = OrbiterBot()
        bot.icon = "✦"
        bot.name = "Daily Digest"
        let botRecord = OrbiterRecord(bot: bot, agentID: botAgentID, binding: binding(botAgentID, displayName: "Orbie · Resume"))

        let emptyBotRecord = OrbiterRecord(bot: OrbiterBot(), agentID: emptyBotAgentID, binding: binding(emptyBotAgentID, displayName: "Orbie · Fallback Tab"))

        let taskRecord = OrbiterRecord(
            agentID: taskAgentID,
            creation: .init(id: UUID(), title: "Fix Login", directory: "/tmp", pluginID: "codex", providerID: nil, forkSource: nil),
            binding: binding(taskAgentID, displayName: "Orbie · Resume")
        )
        let literalResumeRecord = OrbiterRecord(
            agentID: literalResumeTaskID,
            creation: .init(id: UUID(), title: "Resume", directory: "/tmp", pluginID: "codex", providerID: nil, forkSource: nil),
            binding: binding(literalResumeTaskID, displayName: "Orbie · Resume")
        )
        let associatedRecord = OrbiterRecord(
            agentID: associatedAgentID,
            binding: binding(associatedAgentID, displayName: "project · API · v2")
        )

        var main = OrbieRecord(hostID: hostID)
        main.binding = binding(orbieAgentID, displayName: "Orbie · Resume")
        let orbiters = OrbiterIndex(hostID: hostID, agents: [botRecord, emptyBotRecord, taskRecord, literalResumeRecord, associatedRecord])

        // Bot always prefers bot.displayName over stale "Resume" or custom shell names.
        #expect(AgentRoleRecovery.titleForSavedRole(botAgentID, retainedWindowName: "Resume", main: main, orbiters: orbiters) == "✦ Daily Digest")
        #expect(AgentRoleRecovery.titleForSavedRole(botAgentID, retainedWindowName: "Old Name", main: main, orbiters: orbiters) == "✦ Daily Digest")
        // Bot with empty name does not produce a stray icon-only title.
        #expect(AgentRoleRecovery.titleForSavedRole(emptyBotAgentID, retainedWindowName: nil, main: main, orbiters: orbiters) == "Fallback Tab")
        // Task Orbiter honors manual tab rename, ignores "Resume" / shell placeholders and heals back to creation.title.
        #expect(AgentRoleRecovery.titleForSavedRole(taskAgentID, retainedWindowName: "Auth Refactor", main: main, orbiters: orbiters) == "Auth Refactor")
        #expect(AgentRoleRecovery.titleForSavedRole(taskAgentID, retainedWindowName: "Resume", main: main, orbiters: orbiters) == "Fix Login")
        #expect(AgentRoleRecovery.titleForSavedRole(taskAgentID, retainedWindowName: "zsh", main: main, orbiters: orbiters) == "Fix Login")
        // Explicit user creation literally named "Resume" is still preserved.
        #expect(AgentRoleRecovery.titleForSavedRole(literalResumeTaskID, retainedWindowName: nil, main: main, orbiters: orbiters) == "Resume")
        // Associated Orbiter prefers retainedWindowName, otherwise extracts window portion after first " · ".
        #expect(AgentRoleRecovery.titleForSavedRole(associatedAgentID, retainedWindowName: "Backend Worker", main: main, orbiters: orbiters) == "Backend Worker")
        #expect(AgentRoleRecovery.titleForSavedRole(associatedAgentID, retainedWindowName: nil, main: main, orbiters: orbiters) == "API · v2")
        // Orbie preserves custom tab name and heals "Resume" / shell back to "Orbie".
        #expect(AgentRoleRecovery.titleForSavedRole(orbieAgentID, retainedWindowName: "Main Assistant", main: main, orbiters: orbiters) == "Main Assistant")
        #expect(AgentRoleRecovery.titleForSavedRole(orbieAgentID, retainedWindowName: "Resume", main: main, orbiters: orbiters) == "Orbie")
        #expect(AgentRoleRecovery.titleForSavedRole(orbieAgentID, retainedWindowName: nil, main: main, orbiters: orbiters) == "Orbie")
        // Unknown agent or wrong host returns nil.
        #expect(AgentRoleRecovery.titleForSavedRole(.init(hostID: hostID, paneID: UUID()), retainedWindowName: "Stray", main: main, orbiters: orbiters) == nil)
        #expect(AgentRoleRecovery.titleForSavedRole(.init(hostID: UUID(), paneID: botAgentID.paneID), retainedWindowName: "Stray", main: main, orbiters: orbiters) == nil)
    }

    @Test
    func captureSnapshotPreservesWindowNameAcrossShellExitAndClearsOnInvalidation() async throws {
        let f = try await AgentInteractionTestSupport()
        let id = AgentID(hostID: f.hostID, paneID: UUID())
        let conversation = UUID().uuidString
        var state = PaneState(paneId: "%1", currentPath: f.root.path, windowName: "API Worker", agentSession: .init(paneId: "%1", pluginID: "codex"))
        state.claudeSessionID = conversation
        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: state)), processID: "123", runtimeID: "runtime-one")
        let descriptor = AgentResumeDescriptor(pluginID: "codex", sessionID: conversation, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: true)
        let recovery = AgentRoleRecovery(
            file: f.root.appendingPathComponent("resume.json"),
            paneExists: { _ in false },
            launch: { _, _ in throw CancellationError() },
            locate: { _ in nil },
            inspect: { _, _ in nil }
        )

        let livePane = WorkspaceRecoveryPane(id: id.paneID, runtimeID: "%1", directory: f.root.path, agent: descriptor, agentIdentity: identity)
        try await recovery.captureSnapshot(id, pane: livePane, state: state, detected: .init(path: f.root.path, pluginID: "codex", processIDs: ["123"]), scanAvailable: true, windowName: "API Worker", runtimeID: { _ in "runtime-one" })
        #expect(try await recovery.entry(id)?.windowName == "API Worker")

        // Exiting to zsh must not erase the retained tab title.
        var shellState = PaneState(paneId: "%1", currentPath: f.root.path, windowName: "zsh")
        let shellPane = WorkspaceRecoveryPane(id: id.paneID, runtimeID: "%1", directory: f.root.path)
        try await recovery.captureSnapshot(id, pane: shellPane, state: shellState, detected: nil, scanAvailable: true, windowName: "zsh", runtimeID: { _ in nil })
        #expect(try await recovery.entry(id)?.windowName == "API Worker")

        // Renaming the stopped tab before close updates the retained windowName.
        shellState.windowName = "API Worker v2"
        try await recovery.captureSnapshot(id, pane: shellPane, state: shellState, detected: nil, scanAvailable: true, windowName: "API Worker v2", runtimeID: { _ in nil })
        #expect(try await recovery.entry(id)?.windowName == "API Worker v2")

        // Replacing the conversation invalidates and clears the retained windowName.
        var replacedPane = shellPane
        replacedPane.savedAgentIdentityInvalidated = true
        try await recovery.captureSnapshot(id, pane: replacedPane, state: shellState, detected: .init(path: f.root.path, pluginID: "claude-code", processIDs: ["456"]), scanAvailable: true, windowName: "Other", runtimeID: { _ in nil })
        #expect(try await recovery.entry(id)?.invalidated == true)
        #expect(try await recovery.entry(id)?.windowName == nil)
        try await f.cleanup()
    }

    @Test(arguments: [false, true])
    func closedTabRestorePassesResolvedTitleAndEmitsTitleSyncOnce(loseReply: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        let oldID = AgentID(hostID: f.hostID, paneID: UUID())
        let conversation = UUID().uuidString
        let descriptor = AgentResumeDescriptor(pluginID: "codex", sessionID: conversation, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: true)
        let launchedTitles = LockIsolated<[String?]>([])
        let titleSyncs = LockIsolated<[AgentRoleRecovery.ResumedTitleSync]>([])
        let ready = LockIsolated(false)
        let recovery = AgentRoleRecovery(
            file: f.root.appendingPathComponent("resume.json"),
            paneExists: { _ in false },
            launch: { intentID, requestedID, saved, title in
                #expect(requestedID == oldID)
                launchedTitles.withValue { $0.append(title) }
                return try await MainActor.run {
                    let pane = try f.create(intentID, pluginID: saved.pluginID, title: title ?? "Resume", directory: saved.projectPath)
                    f.observations[f.observations.count - 1].conversationID = saved.sessionID
                    if loseReply {
                        throw AgentWorkflowError("Lost reply")
                    }
                    return pane
                }
            },
            locate: { id in await f.launches[id] },
            inspect: { pane, _ in
                guard ready.value else { return nil }
                return try await f.catalog.snapshot(refresh: true).first { $0.workspacePane.isSamePane(as: pane) }
            },
            resolveTitle: { requestedID, retained in
                #expect(requestedID == oldID)
                #expect(retained == "Daily Digest")
                return "✦ Daily Digest"
            },
            onResumedTitleSync: { sync in
                titleSyncs.withValue { $0.append(sync) }
            }
        )

        try await recovery.capture(oldID, descriptor: descriptor, windowName: "Daily Digest", invalidated: false)
        if loseReply {
            await #expect(throws: AgentWorkflowError.self) { try await recovery.restore(oldID) }
        } else {
            await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(oldID) }
        }
        #expect(launchedTitles.value == ["✦ Daily Digest"])
        #expect(titleSyncs.value.isEmpty)

        ready.setValue(true)
        let restored = try #require(try await recovery.checkPendingRestore(oldID))
        #expect(restored.conversationID == conversation)
        #expect(titleSyncs.value.count == 1)
        #expect(titleSyncs.value[0].title == "✦ Daily Digest")
        #expect(titleSyncs.value[0].conversationID == conversation)
        #expect(titleSyncs.value[0].workspacePane == restored.workspacePane)

        // Idempotent repeat checks never replay session rename.
        _ = try await recovery.restore(oldID)
        _ = try await recovery.checkPendingRestore(oldID)
        #expect(titleSyncs.value.count == 1)
        try await f.cleanup()
    }

    @Test(arguments: ["direct", "reconcile", "capture", "concurrent-launch"])
    func inPlaceRestoreEmitsTitleSyncOnceAcrossConfirmationRoutes(route: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let pane = try f.create(UUID(), pluginID: "codex", title: "Custom Tab", directory: f.root.path)
        let live = try #require(try await f.catalog.snapshot(refresh: true).first)
        let descriptor = AgentResumeDescriptor(pluginID: live.pluginID, sessionID: live.conversationID, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: true)
        var state = PaneState(paneId: live.paneID, currentPath: f.root.path, windowName: "Custom Tab", agentSession: .init(paneId: live.paneID, pluginID: live.pluginID))
        state.workspaceIdentity = pane
        state.claudeSessionID = live.conversationID
        let capturedState = state
        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: capturedState)), processID: String(live.processID), runtimeID: live.processRuntimeID)
        let snapshot = WorkspaceRecoveryPane(id: pane.paneID, runtimeID: live.paneID, directory: f.root.path, agent: descriptor, agentIdentity: identity)

        let titleSyncs = LockIsolated<[AgentRoleRecovery.ResumedTitleSync]>([])
        let ready = LockIsolated(route == "direct")
        let recoveryRef = LockIsolated<AgentRoleRecovery?>(nil)
        let recovery = AgentRoleRecovery(
            file: f.root.appendingPathComponent("resume.json"),
            paneExists: { _ in true },
            launch: { _, _, _, _ in
                Issue.record("Must reuse the existing pane")
                throw CancellationError()
            },
            locate: { _ in nil },
            inspect: { _, _ in ready.value ? live : nil },
            resumeExisting: { _, id, _, title, _ in
                #expect(id == live.agentID)
                #expect(title == "Resolved Bot Title")
                if route == "concurrent-launch" {
                    try await #require(recoveryRef.value).captureSnapshot(
                        live.agentID,
                        pane: snapshot,
                        state: capturedState,
                        detected: .init(path: f.root.path, pluginID: live.pluginID, processIDs: [String(live.processID)]),
                        scanAvailable: true,
                        windowName: "Custom Tab",
                        runtimeID: { _ in live.processRuntimeID }
                    )
                    // Must stay deferred while resumeExisting is still running so refined effectiveTitle wins.
                    #expect(titleSyncs.value.isEmpty)
                }
                return .init(pane: pane, title: "Refined Effective Title")
            },
            resolveTitle: { _, _ in "Resolved Bot Title" },
            onResumedTitleSync: { sync in
                titleSyncs.withValue { $0.append(sync) }
            }
        )
        recoveryRef.setValue(recovery)
        try await recovery.capture(live.agentID, descriptor: descriptor, identity: identity, windowName: "Custom Tab", invalidated: false)

        if route == "direct" {
            _ = try await recovery.restore(live.agentID)
        } else {
            await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(live.agentID) }
            #expect(titleSyncs.value.isEmpty)
            ready.setValue(true)
            switch route {
            case "reconcile",
                 "concurrent-launch":
                try await recovery.confirmResume(live)
            case "capture":
                try await recovery.captureSnapshot(
                    live.agentID,
                    pane: snapshot,
                    state: state,
                    detected: .init(path: f.root.path, pluginID: live.pluginID, processIDs: [String(live.processID)]),
                    scanAvailable: true,
                    windowName: "Custom Tab",
                    runtimeID: { _ in live.processRuntimeID }
                )
            default:
                Issue.record("Unexpected route \(route)")
            }
        }

        #expect(titleSyncs.value.count == 1)
        #expect(titleSyncs.value[0].title == "Refined Effective Title")
        #expect(titleSyncs.value[0].conversationID == live.conversationID)
        #expect(try await recovery.entry(live.agentID)?.intent == nil)
        #expect(try await recovery.entry(live.agentID)?.pendingTitleSync == nil)

        // Subsequent confirmResume / captureSnapshot must never duplicate the sync.
        try await recovery.confirmResume(live)
        try await recovery.captureSnapshot(
            live.agentID,
            pane: snapshot,
            state: state,
            detected: .init(path: f.root.path, pluginID: live.pluginID, processIDs: [String(live.processID)]),
            scanAvailable: true,
            windowName: "Custom Tab",
            runtimeID: { _ in live.processRuntimeID }
        )
        #expect(titleSyncs.value.count == 1)
        recoveryRef.setValue(nil)
        try await f.cleanup()
    }

    @Test(arguments: ["associated", "task", "invalidated"])
    func firstCaptureWithoutPriorRecordPreservesManualTitleForOrbiters(kind: String) async throws {
        let f = try await AgentInteractionTestSupport()
        let id = AgentID(hostID: f.hostID, paneID: UUID())
        let conversation = UUID().uuidString
        let paneIdentity = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: id.paneID)
        let binding = AgentWorkflowInstance(
            id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 100, processRuntimeID: "rt",
            workspacePane: paneIdentity, paneID: "%1", conversationID: conversation,
            displayName: "Orbie · API Worker", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
        )
        let record = if kind == "task" {
            OrbiterRecord(
                agentID: id,
                creation: .init(id: UUID(), title: "API Worker", directory: f.root.path, pluginID: "codex", providerID: nil, forkSource: nil),
                binding: binding
            )
        } else {
            OrbiterRecord(agentID: id, binding: binding)
        }
        let main = OrbieRecord(hostID: f.hostID)
        let orbiters = OrbiterIndex(hostID: f.hostID, agents: [record])
        let descriptor = AgentResumeDescriptor(
            pluginID: "codex", sessionID: conversation, projectPath: f.root.path,
            configurationRoot: f.root.path, usesDefaultConfiguration: true
        )
        let launchedTitles = LockIsolated<[String?]>([])
        let titleSyncs = LockIsolated<[AgentRoleRecovery.ResumedTitleSync]>([])
        let allowDescriptorRecovery = LockIsolated(false)
        let recovery = AgentRoleRecovery(
            file: f.root.appendingPathComponent("resume.json"),
            paneExists: { _ in false },
            launch: { intentID, _, saved, title in
                launchedTitles.withValue { $0.append(title) }
                return try await MainActor.run {
                    let pane = try f.create(intentID, pluginID: saved.pluginID, title: title ?? "Resume", directory: saved.projectPath)
                    f.observations[f.observations.count - 1].conversationID = saved.sessionID
                    return pane
                }
            },
            locate: { id in await f.launches[id] },
            inspect: { pane, _ in
                try await f.catalog.snapshot(refresh: true).first { $0.workspacePane.isSamePane(as: pane) }
            },
            recoverDescriptor: { _, _ in
                allowDescriptorRecovery.value ? descriptor : nil
            },
            resolveTitle: { requestedID, retained in
                AgentRoleRecovery.titleForSavedRole(requestedID, retainedWindowName: retained, main: main, orbiters: orbiters)
            },
            onResumedTitleSync: { sync in
                titleSyncs.withValue { $0.append(sync) }
            }
        )

        if kind == "invalidated" {
            try await recovery.capture(id, descriptor: nil, invalidated: true)
        }
        let shellPane = WorkspaceRecoveryPane(id: id.paneID, runtimeID: "%1", directory: f.root.path)
        let shellState = PaneState(paneId: "%1", currentPath: f.root.path, windowName: "API Worker v2")
        try await recovery.captureSnapshot(id, pane: shellPane, state: shellState, detected: nil, scanAvailable: true, windowName: "API Worker v2", runtimeID: { _ in nil })

        if kind == "invalidated" {
            #expect(try await recovery.entry(id)?.invalidated == true)
            #expect(try await recovery.entry(id)?.windowName == nil)
            allowDescriptorRecovery.setValue(true)
            await #expect(throws: AgentWorkflowError.self) { try await recovery.restore(id) }
            #expect(launchedTitles.value.isEmpty && titleSyncs.value.isEmpty)
            try await f.cleanup()
            return
        }

        // First shell-exit capture retains the manual tab title without acting as recovery evidence.
        let retained = try #require(try await recovery.entry(id))
        #expect(retained.windowName == "API Worker v2")
        #expect(retained.descriptor == nil && retained.identity == nil)
        await #expect(throws: AgentWorkflowError.self) { try await recovery.restore(id) }
        #expect(launchedTitles.value.isEmpty)

        // Once native history verifies the conversation, both launch and session rename receive "API Worker v2".
        allowDescriptorRecovery.setValue(true)
        let restored = try await recovery.restore(id)
        #expect(restored.conversationID == conversation)
        #expect(launchedTitles.value == ["API Worker v2"])
        #expect(titleSyncs.value.count == 1)
        #expect(titleSyncs.value[0].title == "API Worker v2")
        try await f.cleanup()
    }

    @Test(arguments: [false, true])
    func inPlaceBaselineCarriesWithinProcessAndOmitsRevisionAcrossRestart(simulateRestart: Bool) async throws {
        let f = try await AgentInteractionTestSupport()
        let pane = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let id = AgentID(hostID: f.hostID, paneID: pane.paneID)
        let conversation = UUID().uuidString
        let descriptor = AgentResumeDescriptor(pluginID: "codex", sessionID: conversation, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: "/usr/local/bin/codex")
        let initialBaseline = AgentRoleRecovery.WindowBaseline(windowID: pane.windowID, windowName: "✦ Old Bot", renameRevision: 3)
        let file = f.root.appendingPathComponent("resume.json")
        let syncs = LockIsolated<[AgentRoleRecovery.ResumedTitleSync]>([])

        let first = AgentRoleRecovery(
            file: file,
            paneExists: { _ in true },
            launch: { _, _, _, _ in Issue.record("Expected in-place resume")
                return pane
            },
            locate: { _ in nil },
            inspect: { _, _ in nil },
            resumeExisting: { _, _, _, title, baseline in
                #expect(baseline == initialBaseline)
                return .init(pane: pane, title: title, windowTitleApplied: false, previousWindowName: baseline?.windowName, windowBaseline: baseline)
            },
            resolveTitle: { _, _ in "✦ Lost Reply" },
            currentWindowBaseline: { _ in initialBaseline },
            onResumedTitleSync: { sync in syncs.withValue { $0.append(sync) } }
        )
        try await first.capture(id, descriptor: descriptor, invalidated: false)
        await #expect(throws: AgentRoleRecovery.Starting.self) { try await first.restore(id) }

        let live = AgentWorkflowInstance(
            id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 320, processRuntimeID: "rt-baseline",
            workspacePane: pane, paneID: "%1", conversationID: conversation,
            displayName: "Orbie · ✦ Old Bot", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
        )

        if simulateRestart {
            let restarted = AgentRoleRecovery(
                file: file,
                paneExists: { _ in true },
                launch: { _, _, _, _ in pane },
                locate: { _ in nil },
                inspect: { _, _ in nil },
                onResumedTitleSync: { sync in syncs.withValue { $0.append(sync) } }
            )
            try await restarted.confirmResume(live)
        } else {
            try await first.confirmResume(live)
        }

        #expect(syncs.value.count == 1)
        let sync = try #require(syncs.value.first)
        #expect(sync.title == "✦ Lost Reply")
        #expect(sync.restoreWindowFrom == "✦ Old Bot")
        if simulateRestart {
            #expect(sync.restoreWindowBaseline == nil)
        } else {
            #expect(sync.restoreWindowBaseline == initialBaseline)
        }
        try await f.cleanup()
    }

    @Test
    func manualRenameCancellationPersistsAcrossInFlightWritebackAndRestart() async throws {
        let f = try await AgentInteractionTestSupport()
        let pane = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: UUID())
        let id = AgentID(hostID: f.hostID, paneID: pane.paneID)
        let conversation = UUID().uuidString
        let descriptor = AgentResumeDescriptor(pluginID: "codex", sessionID: conversation, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: "/usr/local/bin/codex")
        let initialBaseline = AgentRoleRecovery.WindowBaseline(windowID: pane.windowID, windowName: "✦ Old Bot", renameRevision: 0)
        let file = f.root.appendingPathComponent("resume.json")
        let syncs = LockIsolated<[AgentRoleRecovery.ResumedTitleSync]>([])
        let resumeStarted = LockIsolated(false)
        let releaseResume = LockIsolated(false)

        let recovery = AgentRoleRecovery(
            file: file,
            paneExists: { _ in true },
            launch: { _, _, _, _ in Issue.record("Expected in-place resume")
                return pane
            },
            locate: { _ in nil },
            inspect: { _, _ in nil },
            resumeExisting: { _, _, _, title, baseline in
                resumeStarted.setValue(true)
                while !releaseResume.value {
                    try await Task.sleep(for: .milliseconds(10))
                }
                return .init(pane: pane, title: title, windowTitleApplied: false, previousWindowName: baseline?.windowName, windowBaseline: baseline)
            },
            resolveTitle: { _, _ in "✦ Lost Reply" },
            currentWindowBaseline: { _ in initialBaseline },
            onResumedTitleSync: { sync in syncs.withValue { $0.append(sync) } }
        )
        try await recovery.capture(id, descriptor: descriptor, invalidated: false)

        let restoreTask = Task {
            await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(id) }
        }
        for _ in 0..<200 where !resumeStarted.value {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(resumeStarted.value)

        // Manual rename arrives while resumeExisting is still in flight.
        await recovery.cancelPendingTitleSyncForManualRename(paneIDs: [pane.paneID], windowID: pane.windowID)
        releaseResume.setValue(true)
        _ = await restoreTask.value

        // Write-back after resumeExisting finishes must preserve cancellation while keeping recovery state.
        let persisted = try #require(try await recovery.entry(id)?.intent)
        #expect(persisted.attempted == true)
        #expect(persisted.pane == pane)
        #expect(persisted.title == nil)
        #expect(persisted.titleSyncDone == true)
        #expect(persisted.windowTitleApplied == true)

        // Simulate Host restart reading the persisted resume.json and confirming the live conversation.
        let restarted = AgentRoleRecovery(
            file: file,
            paneExists: { _ in true },
            launch: { _, _, _, _ in pane },
            locate: { _ in nil },
            inspect: { _, _ in nil },
            onResumedTitleSync: { sync in syncs.withValue { $0.append(sync) } }
        )
        let live = AgentWorkflowInstance(
            id: UUID(), hostID: f.hostID, pluginID: "codex", processID: 321, processRuntimeID: "rt-cancel",
            workspacePane: pane, paneID: "%1", conversationID: conversation,
            displayName: "Orbie · ✦ Old Bot", workingDirectory: f.root.path, capabilities: nil, readiness: .ready
        )
        try await restarted.confirmResume(live)

        #expect(try await restarted.entry(id)?.intent == nil)
        #expect(syncs.value.isEmpty)
        try await f.cleanup()
    }

    @Test
    func manualRenameCancellationRespectsAuthoritativeDestinationWindowID() async throws {
        let f = try await AgentInteractionTestSupport()
        let oldWindowID = UUID()
        let newWindowID = UUID()
        let paneID = UUID()
        let movedPane = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: newWindowID, paneID: paneID)
        let id = AgentID(hostID: f.hostID, paneID: paneID)
        let conversation = UUID().uuidString
        let descriptor = AgentResumeDescriptor(pluginID: "codex", sessionID: conversation, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: "/usr/local/bin/codex")
        let initialBaseline = AgentRoleRecovery.WindowBaseline(windowID: oldWindowID, windowName: "Project", renameRevision: 0)
        let movedBaseline = AgentRoleRecovery.WindowBaseline(windowID: newWindowID, windowName: "Project", renameRevision: nil)
        let syncs = LockIsolated<[AgentRoleRecovery.ResumedTitleSync]>([])

        let recovery = AgentRoleRecovery(
            file: f.root.appendingPathComponent("resume.json"),
            paneExists: { _ in true },
            launch: { _, _, _, _ in Issue.record("Expected in-place resume")
                return movedPane
            },
            locate: { _ in nil },
            inspect: { _, _ in nil },
            resumeExisting: { _, _, _, title, _ in
                .init(pane: movedPane, title: title, windowTitleApplied: true, previousWindowName: "Project", windowBaseline: movedBaseline)
            },
            resolveTitle: { _, _ in "✦ Lost Reply" },
            currentWindowBaseline: { _ in initialBaseline },
            onResumedTitleSync: { sync in syncs.withValue { $0.append(sync) } }
        )
        try await recovery.capture(id, descriptor: descriptor, invalidated: false)
        await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(id) }

        // Even if a stale caller passes paneID for oldWindowID, the intent's authoritative
        // windowID is newWindowID and must not be cancelled.
        await recovery.cancelPendingTitleSyncForManualRename(paneIDs: [paneID], windowID: oldWindowID)
        let keptIntent = try #require(try await recovery.entry(id)?.intent)
        #expect(keptIntent.title == "✦ Lost Reply")
        #expect(keptIntent.titleSyncDone != true)

        // Renaming newWindowID cancels the moved intent.
        await recovery.cancelPendingTitleSyncForManualRename(paneIDs: [], windowID: newWindowID)
        let cancelledIntent = try #require(try await recovery.entry(id)?.intent)
        #expect(cancelledIntent.title == nil)
        #expect(cancelledIntent.titleSyncDone == true)
        #expect(syncs.value.isEmpty)

        // When intent.pane is still nil in-flight after a split, renaming oldWindowID
        // with only its remaining sibling pane must not cancel the moved role.
        let siblingPaneID = UUID()
        let secondPaneID = UUID()
        let secondID = AgentID(hostID: f.hostID, paneID: secondPaneID)
        let secondMoved = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: secondPaneID)
        let inFlightPaused = LockIsolated(false)
        let releaseInFlight = LockIsolated(false)
        let secondRecovery = AgentRoleRecovery(
            file: f.root.appendingPathComponent("resume-inflight.json"),
            paneExists: { _ in true },
            launch: { _, _, _, _ in secondMoved },
            locate: { _ in nil },
            inspect: { _, _ in nil },
            resumeExisting: { _, _, _, title, _ in
                inFlightPaused.setValue(true)
                while !releaseInFlight.value {
                    try await Task.sleep(for: .milliseconds(10))
                }
                return .init(pane: secondMoved, title: title, windowTitleApplied: true, previousWindowName: "Project", windowBaseline: .init(windowID: secondMoved.windowID, windowName: "Project", renameRevision: nil))
            },
            resolveTitle: { _, _ in "✦ Lost Reply" },
            currentWindowBaseline: { _ in initialBaseline },
            onResumedTitleSync: { sync in syncs.withValue { $0.append(sync) } }
        )
        try await secondRecovery.capture(secondID, descriptor: descriptor, invalidated: false)
        let task = Task {
            await #expect(throws: AgentRoleRecovery.Starting.self) { try await secondRecovery.restore(secondID) }
        }
        for _ in 0..<200 where !inFlightPaused.value {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(inFlightPaused.value)
        await secondRecovery.cancelPendingTitleSyncForManualRename(paneIDs: [siblingPaneID], windowID: oldWindowID)
        releaseInFlight.setValue(true)
        _ = await task.value

        let uncancelled = try #require(try await secondRecovery.entry(secondID)?.intent)
        #expect(uncancelled.title == "✦ Lost Reply")
        #expect(uncancelled.titleSyncDone != true)
        try await f.cleanup()
    }

    @Test
    func captureSnapshotRetainsPendingIntentWhenLiveWindowCannotBeVerifiedOrMismatches() async throws {
        let f = try await AgentInteractionTestSupport()
        let paneID = UUID()
        let oldPane = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: paneID)
        let movedPane = WorkspacePaneIdentity(serverID: "1:1", sessionID: UUID(), windowID: UUID(), paneID: paneID)
        let id = AgentID(hostID: f.hostID, paneID: paneID)
        let conversation = UUID().uuidString
        let descriptor = AgentResumeDescriptor(pluginID: "codex", sessionID: conversation, projectPath: f.root.path, configurationRoot: f.root.path, usesDefaultConfiguration: false, executable: "/usr/local/bin/codex")
        let syncs = LockIsolated<[AgentRoleRecovery.ResumedTitleSync]>([])
        let liveIdentityResult = LockIsolated<WorkspacePaneIdentity?>(nil)

        let recovery = AgentRoleRecovery(
            file: f.root.appendingPathComponent("resume-live-check.json"),
            paneExists: { _ in true },
            launch: { _, _, _, _ in movedPane },
            locate: { _ in nil },
            inspect: { _, _ in nil },
            resumeExisting: { _, _, _, title, _ in
                .init(pane: movedPane, title: title, windowTitleApplied: true, previousWindowName: "✦ Lost Reply", windowBaseline: .init(windowID: movedPane.windowID, windowName: "✦ Lost Reply", renameRevision: nil))
            },
            resolveTitle: { _, _ in "✦ Lost Reply" },
            currentWindowBaseline: { _ in .init(windowID: oldPane.windowID, windowName: "✦ Lost Reply", renameRevision: nil) },
            livePaneIdentity: { _, _ in liveIdentityResult.value },
            onResumedTitleSync: { sync in syncs.withValue { $0.append(sync) } }
        )
        try await recovery.capture(id, descriptor: descriptor, invalidated: false)
        await #expect(throws: AgentRoleRecovery.Starting.self) { try await recovery.restore(id) }

        var staleState = PaneState(paneId: "%2", currentPath: f.root.path, windowName: "✦ Lost Reply", workspaceIdentity: oldPane)
        staleState.agentSession = .init(paneId: "%2", pluginID: "codex", state: .idle, processRuntimeID: "rt-live-check")
        staleState.claudeSessionID = conversation
        let identity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: staleState)), processID: "420", runtimeID: "rt-live-check")
        let snapshot = WorkspaceRecoveryPane(id: paneID, runtimeID: "%2", directory: f.root.path, agent: descriptor, agentIdentity: identity)
        let detected = TmuxService.DetectedAgentPane(path: f.root.path, pluginID: "codex", processIDs: ["420"])

        // When live tmux verification is unavailable, captureSnapshot retains intent instead of dropping sync.
        try await recovery.captureSnapshot(id, pane: snapshot, state: staleState, detected: detected, scanAvailable: true, windowName: "✦ Lost Reply", runtimeID: { _ in "rt-live-check" })
        #expect(try await recovery.entry(id)?.intent != nil)
        #expect(syncs.value.isEmpty)

        // When live tmux returns the real post-move window, captureSnapshot confirms with movedPane once.
        liveIdentityResult.setValue(movedPane)
        try await recovery.captureSnapshot(id, pane: snapshot, state: staleState, detected: detected, scanAvailable: true, windowName: "✦ Lost Reply", runtimeID: { _ in "rt-live-check" })
        #expect(try await recovery.entry(id)?.intent == nil)
        #expect(syncs.value.count == 1)
        #expect(syncs.value[0].workspacePane == movedPane)

        // Pure unit-test path without livePaneIdentity still refuses to consume intent using stale oldPane.
        let unitSyncs = LockIsolated<[AgentRoleRecovery.ResumedTitleSync]>([])
        let unitRecovery = AgentRoleRecovery(
            file: f.root.appendingPathComponent("resume-unit-check.json"),
            paneExists: { _ in true },
            launch: { _, _, _, _ in movedPane },
            locate: { _ in nil },
            inspect: { _, _ in nil },
            resumeExisting: { _, _, _, title, _ in
                .init(pane: movedPane, title: title, windowTitleApplied: true, previousWindowName: "✦ Lost Reply", windowBaseline: .init(windowID: movedPane.windowID, windowName: "✦ Lost Reply", renameRevision: nil))
            },
            resolveTitle: { _, _ in "✦ Lost Reply" },
            currentWindowBaseline: { _ in .init(windowID: oldPane.windowID, windowName: "✦ Lost Reply", renameRevision: nil) },
            onResumedTitleSync: { sync in unitSyncs.withValue { $0.append(sync) } }
        )
        try await unitRecovery.capture(id, descriptor: descriptor, invalidated: false)
        await #expect(throws: AgentRoleRecovery.Starting.self) { try await unitRecovery.restore(id) }
        try await unitRecovery.captureSnapshot(id, pane: snapshot, state: staleState, detected: detected, scanAvailable: true, windowName: "✦ Lost Reply", runtimeID: { _ in "rt-live-check" })
        #expect(try await unitRecovery.entry(id)?.intent != nil)
        #expect(unitSyncs.value.isEmpty)

        var freshState = staleState
        freshState.workspaceIdentity = movedPane
        let freshIdentity = try AgentSessionIdentity(source: #require(AgentForkSource(pane: freshState)), processID: "420", runtimeID: "rt-live-check")
        let freshSnapshot = WorkspaceRecoveryPane(id: paneID, runtimeID: "%2", directory: f.root.path, agent: descriptor, agentIdentity: freshIdentity)
        try await unitRecovery.captureSnapshot(id, pane: freshSnapshot, state: freshState, detected: detected, scanAvailable: true, windowName: "✦ Lost Reply", runtimeID: { _ in "rt-live-check" })
        #expect(try await unitRecovery.entry(id)?.intent == nil)
        #expect(unitSyncs.value.count == 1)
        #expect(unitSyncs.value[0].workspacePane == movedPane)
        try await f.cleanup()
    }
}

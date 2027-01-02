#if os(macOS)
    import AppKit
    import Observation
    import SwiftUI
#endif
@testable import CtrlxCommon
@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing

@MainActor
struct AgentScheduleUITests {
    @Test
    func tc33AndTc38OldHostEndpointHidesAndRejectsSchedulesAndHostSwitchClearsDetail() async {
        let hostID = UUID()
        let scheduleID = UUID()
        var performScheduleCalled = false

        let oldHost = AgentWorkflowEndpoint(
            id: "pair-h0",
            name: "Old Host H0",
            connected: { true },
            supported: { true },
            supportsSchedules: { false },
            perform: { _ in AgentWorkflowResponse(hostID: hostID) },
            performSchedule: { _ in
                performScheduleCalled = true
                return AgentScheduleResponse(hostID: hostID, hostTimeZoneID: "UTC")
            }
        )
        #expect(oldHost.supportsSchedules == false)
        await #expect(throws: AgentScheduleError.self) {
            _ = try await oldHost.requestSchedule(.list, hostID: hostID)
        }
        #expect(performScheduleCalled == false)

        // Switching from H1 (.schedule detail) to H2 clears H1's split detail cleanly (zero cross-Host bleed).
        let nav = AgentWorkflowNavigation()
        let h1Dest = AgentWorkflowNavigation.Destination.schedule(route: "pair-h1", hostID: hostID, id: scheduleID)
        nav.applyNavigationImmediately(to: [.host("pair-h1"), h1Dest])
        #expect(AgentWorkflowRouteResolution.resolvedSplitDetail(for: "pair-h1", navigation: nav) == h1Dest)
        #expect(AgentWorkflowRouteResolution.resolvedSplitDetail(for: "pair-h2", navigation: nav) == nil)
        #expect(AgentWorkflowRouteResolution.resolvedSplitDetail(for: "pair-h0", navigation: nav) == nil)
    }

    @Test
    func tc40DateFormattingHonorsHostTimeZoneAndOutcomePresentationCoversAllOutcomes() {
        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let date = cal.date(from: DateComponents(year: 2027, month: 1, day: 4, hour: 1, minute: 30, second: 0))!

        let shanghaiText = AgentScheduleDateFormatting.format(date, timeZoneID: "Asia/Shanghai")
        let laText = AgentScheduleDateFormatting.format(date, timeZoneID: "America/Los_Angeles")
        #expect(shanghaiText != laText)

        for outcome in [AgentScheduleRunOutcome.succeeded, .failed, .skipped, .missed, .uncertain] {
            let presentation = AgentScheduleDateFormatting.outcomePresentation(outcome)
            #expect(!presentation.title.isEmpty)
        }
    }

    // MARK: - R9, R15, R16, R17: Built-in preset roles + dynamic QA, lossless anchor/maxRounds, Host TZ calendar, paginated catalog

    @Test
    func r9R15R16R17EditorRolesRoundTripTimeZoneAndPagination() async throws {
        let hostID = UUID()
        let feature = AgentWorkflowScenario.feature

        // R9: Built-in Feature preset exposes Developer + Reviewer, and dynamically adds QA when acceptance == true!
        let baseRoles = try #require(AgentScheduleEditorView.activeWorkflowRoles(
            definitionID: feature.presetID,
            hostID: hostID,
            presetOptions: nil,
            customDefinition: nil
        ))
        #expect(baseRoles.roles.map(\.id) == [feature.leadRoleID, feature.reviewerRoleID])

        let acceptanceOpts = try AgentScheduleEditorView.resolvedPresetOptions(
            definitionID: feature.presetID,
            commit: true,
            acceptance: true,
            publish: false,
            requiresArtifacts: true,
            maxRoundsText: "5"
        ).get()
        // R15: maximumRounds preserved alongside commit & acceptance!
        #expect(acceptanceOpts?.commit == true)
        #expect(acceptanceOpts?.acceptance == true)
        #expect(acceptanceOpts?.maximumRounds == 5)

        let qaRoles = try #require(AgentScheduleEditorView.activeWorkflowRoles(
            definitionID: feature.presetID,
            hostID: hostID,
            presetOptions: acceptanceOpts,
            customDefinition: nil
        ))
        #expect(qaRoles.roles.map(\.id) == [feature.leadRoleID, feature.reviewerRoleID, feature.qaRoleID])

        // R15: Unedited interval preserves exact original anchor; changed minutes re-anchors to now.
        let originalAnchor = Date(timeIntervalSince1970: 1_800_000_000)
        let laterNow = originalAnchor.addingTimeInterval(4_321)
        let preserved = AgentScheduleEditorView.resolvedIntervalTrigger(
            minutes: 15,
            preservedAnchor: originalAnchor,
            initialMinutes: 15,
            now: laterNow
        )
        #expect(preserved == .interval(minutes: 15, anchor: originalAnchor))
        let changed = AgentScheduleEditorView.resolvedIntervalTrigger(
            minutes: 30,
            preservedAnchor: originalAnchor,
            initialMinutes: 15,
            now: laterNow
        )
        #expect(changed == .interval(minutes: 30, anchor: laterNow))

        // R16: Host calendar enforces Host timezone rather than Viewer timezone.
        let shanghaiCal = AgentScheduleEditorView.resolvedHostCalendar(timeZoneID: "Asia/Shanghai")
        #expect(shanghaiCal.timeZone.identifier == "Asia/Shanghai")

        // R17: Paginated catalog (`endpoint.instances(hostID:)`) locates Agents beyond page 1 (offset > 0).
        let page1Agent = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 101,
            processRuntimeID: "rt-1",
            workspacePane: WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "conv-1",
            displayName: "Page 1 Agent",
            workingDirectory: "/work",
            capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let page2Agent = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 102,
            processRuntimeID: "rt-2",
            workspacePane: WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%2",
            conversationID: "conv-2",
            displayName: "Page 2 Agent",
            workingDirectory: "/work",
            capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        var requestedOffsets: [Int] = []
        let endpoint = AgentWorkflowEndpoint(
            id: "pair-paged",
            name: "Paged Host",
            connected: { true },
            supported: { true },
            supportsSchedules: { true },
            perform: { command in
                var resp = AgentWorkflowResponse(hostID: hostID)
                if case let .catalog(offset) = command.operation {
                    requestedOffsets.append(offset)
                    if offset == 0 {
                        resp.instances = AgentWorkflowPage(items: [page1Agent], nextOffset: 1)
                    } else {
                        resp.instances = AgentWorkflowPage(items: [page2Agent], nextOffset: nil)
                    }
                }
                return resp
            }
        )
        let allInstances = try await endpoint.instances(hostID: hostID)
        #expect(requestedOffsets == [0, 1])
        #expect(allInstances.contains(where: { $0.agentID == page2Agent.agentID }))
    }

    // MARK: - R6, R9-a, R9-b (Round 2): Preserve v1 bindings on rename, Room-only role candidates, clear followBoundRole dir

    @Test
    func r6R9aR9bEditorPreservesV1BindingsScopesRoomMembersAndClearsFollowBoundRoleDir() throws {
        let hostID = UUID()
        let roomA = UUID()
        let roleA = UUID()
        let roleB = UUID()
        let agentA = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 201,
            processRuntimeID: "rt-a",
            workspacePane: WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%1",
            conversationID: "conv-a",
            displayName: "Agent A",
            workingDirectory: "/work/project-a",
            capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )
        let agentB = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: "codex",
            processID: 202,
            processRuntimeID: "rt-b",
            workspacePane: WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
            paneID: "%2",
            conversationID: "conv-b",
            displayName: "Agent B (Room B)",
            workingDirectory: "/work/project-b",
            capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024),
            readiness: .ready
        )

        // R6: Existing custom Workflow v1 binds roleA & roleB; v2 removed roleB (activeRoleIDs == [roleA]).
        // A routine rename (no structural edits) MUST keep BOTH roleA & roleB unpruned so server preserves v1 drift detection!
        let defID = UUID()
        let existingWF = AgentScheduleWorkflowAction(
            definitionID: defID,
            definitionName: "Custom WF",
            expectedRevision: 1,
            roomID: roomA,
            roleBindings: [roleA: agentA.target, roleB: agentB.target]
        )
        let routineSave = AgentScheduleEditorView.resolvedWorkflowRoleOverridesForSave(
            existing: existingWF,
            selectedDefinitionID: defID,
            selectedRoomID: roomA,
            presetOptions: nil,
            editedBindings: existingWF.roleBindings,
            editedLaunchSpecs: [:],
            activeRoleIDs: [roleA]
        )
        #expect(routineSave.isUnchangedStructure == true)
        #expect(routineSave.roleBindings == existingWF.roleBindings)

        // Explicit structural edit (re-binding roleA to another target) prunes removed v2 roleB cleanly.
        let editedSave = AgentScheduleEditorView.resolvedWorkflowRoleOverridesForSave(
            existing: existingWF,
            selectedDefinitionID: defID,
            selectedRoomID: roomA,
            presetOptions: nil,
            editedBindings: [roleA: agentB.target, roleB: agentB.target],
            editedLaunchSpecs: [:],
            activeRoleIDs: [roleA]
        )
        #expect(editedSave.isUnchangedStructure == false)
        #expect(editedSave.roleBindings == [roleA: agentB.target])

        // R9-a: Role candidates MUST be strictly restricted to selected Room members (never leak Room B's Agent B!).
        let workspaceRoomA = WorkspaceRoom(
            id: roomA,
            name: "Room A",
            members: [WorkspaceRoomMember(hostID: hostID, paneID: agentA.workspacePane.paneID)]
        )
        let scopedFromCatalog = AgentScheduleEditorView.roomScopedWorkflowCandidates(
            roomID: roomA,
            supportsRoomWorkflows: true,
            roomCatalogInstances: [agentA],
            localAgents: [agentA, agentB],
            room: workspaceRoomA
        )
        #expect(scopedFromCatalog.map(\.agentID) == [agentA.agentID])

        // If Room catalog failed AND Room is unknown, returns empty (NEVER falls back to unrelated Host Agents!).
        let failedCatalogUnknownRoom = AgentScheduleEditorView.roomScopedWorkflowCandidates(
            roomID: roomA,
            supportsRoomWorkflows: true,
            roomCatalogInstances: nil,
            localAgents: [agentA, agentB],
            room: nil
        )
        #expect(failedCatalogUnknownRoom.isEmpty)

        // R9-b: Switching Auto-create spec FROM `.newRoom` TO `.followBoundRole` clears stale explicit `workingDirectory`
        // so `AgentWorkflowDirectoryCheck` resolves it to the bound Developer's `/work/project-a`!
        let newRoomSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .newRoom,
            workingDirectory: "/Users/alice"
        )
        let switchedSpec = AgentScheduleEditorView.launchSpec(
            newRoomSpec,
            changingDestinationTo: .followBoundRole,
            fallbackDirectory: "/Users/alice"
        )
        #expect(switchedSpec.destination == .followBoundRole)
        #expect(switchedSpec.workingDirectory == nil)

        // R9-b (Round 3): Editing ANOTHER role's engine preserves Role 1's valid pre-existing `.followBoundRole` explicit directory!
        let feature = AgentWorkflowScenario.feature
        let role1ExistingSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .followBoundRole,
            workingDirectory: "/work/explicit-primary"
        )
        let role2ExistingSpec = AgentWorkflowAgentLaunchSpec(
            pluginID: "codex",
            destination: .followBoundRole,
            workingDirectory: nil
        )
        let existingAutoWF = AgentScheduleWorkflowAction(
            definitionID: feature.presetID,
            definitionName: "Feature",
            expectedRevision: 1,
            roomID: roomA,
            roleBindings: [:],
            roleLaunchSpecs: [feature.leadRoleID: role1ExistingSpec, feature.reviewerRoleID: role2ExistingSpec]
        )
        var role2UpdatedEngine = role2ExistingSpec
        role2UpdatedEngine.pluginID = "claude-code"
        let engineEditSave = AgentScheduleEditorView.resolvedWorkflowRoleOverridesForSave(
            existing: existingAutoWF,
            selectedDefinitionID: feature.presetID,
            selectedRoomID: roomA,
            presetOptions: nil,
            editedBindings: [:],
            editedLaunchSpecs: [feature.leadRoleID: role1ExistingSpec, feature.reviewerRoleID: role2UpdatedEngine],
            activeRoleIDs: [feature.leadRoleID, feature.reviewerRoleID]
        )
        #expect(engineEditSave.isUnchangedStructure == false)
        #expect(engineEditSave.roleLaunchSpecs[feature.leadRoleID]?.workingDirectory == "/work/explicit-primary")
        #expect(engineEditSave.roleLaunchSpecs[feature.reviewerRoleID]?.pluginID == "claude-code")

        let def = try feature.builtInDefinition(hostID: hostID).applyingRoleOverrides(
            bindings: [feature.leadRoleID: agentA.target],
            launchSpecs: [feature.reviewerRoleID: switchedSpec],
            allowsCrossHost: true
        )
        let dirCheck = AgentWorkflowDirectoryCheck.evaluate(definition: def, instances: [agentA])
        let reviewerDir = dirCheck.roles.first(where: { $0.roleID == feature.reviewerRoleID })
        #expect(reviewerDir?.normalizedDirectory == "/work/project-a")
        #expect(dirCheck.hasCrossRoleMismatch == false)

        // R9-a (P3): Stale Room catalog / custom definition responses arriving after a Room/Workflow switch are ignored!
        let reqA = UUID()
        let reqB = UUID()
        let roomB = UUID()
        #expect(AgentScheduleEditorView.shouldApplyScopedFetch(requestID: reqA, latestRequestID: reqB, requestedID: roomA, currentID: roomB) == false)
        #expect(AgentScheduleEditorView.shouldApplyScopedFetch(requestID: reqA, latestRequestID: reqB, requestedID: roomA, currentID: roomA) == false)
        #expect(AgentScheduleEditorView.shouldApplyScopedFetch(requestID: reqB, latestRequestID: reqB, requestedID: roomB, currentID: roomB) == true)
    }

    @Test
    @MainActor
    func r19IOSScheduleNotificationRoutingHandlesSheetDismissAndMainNavigation() {
        let hostID = UUID()
        let scheduleID = UUID()
        let target = AgentScheduleNotificationTarget(hostID: hostID, scheduleID: scheduleID, fireID: UUID())
        let mainNav = AgentWorkflowNavigation()
        let sheetNav = AgentWorkflowNavigation(handoffsExternalNotificationsToParent: true)

        // 1. Clean Agent sheet presented -> asks ContentView to dismiss sheet WITHOUT consuming pendingSchedule yet.
        sheetNav.isPresented = true
        let dismissOutcome = IOSWorkflowTabRouting.routeScheduleNotification(
            target: target,
            pairID: "pair-1",
            pairedHostIDs: ["pair-1"],
            mainNavigation: mainNav,
            agentSheetNavigation: sheetNav
        )
        #expect(dismissOutcome.dismissAgentSheet == true)
        #expect(dismissOutcome.consumePending == false)
        #expect(dismissOutcome.tab == nil)
        #expect(mainNav.path.isEmpty)

        // 2. Sheet finishes dismissing (onDismiss re-runs openScheduleNotification) -> opens schedule & switches to Workflows tab!
        sheetNav.isPresented = false
        let openOutcome = IOSWorkflowTabRouting.routeScheduleNotification(
            target: target,
            pairID: "pair-1",
            pairedHostIDs: ["pair-1"],
            mainNavigation: mainNav,
            agentSheetNavigation: sheetNav
        )
        #expect(openOutcome.dismissAgentSheet == false)
        #expect(openOutcome.consumePending == true)
        #expect(openOutcome.tab == .workflows)
        #expect(mainNav.path == [.host("pair-1"), .schedule(route: "pair-1", hostID: hostID, id: scheduleID)])

        // 3. Unpaired host -> consumes pending & reports issue.
        let unpairedOutcome = IOSWorkflowTabRouting.routeScheduleNotification(
            target: target,
            pairID: "pair-gone",
            pairedHostIDs: ["pair-1"],
            mainNavigation: mainNav,
            agentSheetNavigation: sheetNav
        )
        #expect(unpairedOutcome.consumePending == true)
        #expect(unpairedOutcome.issue != nil)
        #expect(unpairedOutcome.tab == nil)
    }

    // MARK: - F7-a & F7-b (TC39 / TC40): Host-authoritative Rooms, delayed SessionState reconnect & fallback tags

    @Test
    @MainActor
    func f7HostAuthoritativeRoomResolutionAndPreservedUnavailableRoomTag() {
        let r1 = WorkspaceRoom(id: UUID(), name: "R1-QA")
        let r2 = WorkspaceRoom(id: UUID(), name: "R2-QA")
        let missingRoomID = UUID()

        // 1. Authoritative target Host `.rooms` always wins for both local and remote endpoints
        //    (including H2 local or third-party Viewer when H2's Room Storage points to H1!).
        #expect(AgentScheduleEditorView.resolvedAvailableRooms(
            endpointID: "local",
            loadedHostRooms: [r1],
            localEnvironmentRooms: [r2]
        ).map(\.id) == [r1.id])
        #expect(AgentScheduleEditorView.resolvedAvailableRooms(
            endpointID: "pair-h2",
            loadedHostRooms: [r1],
            localEnvironmentRooms: [r2]
        ).map(\.id) == [r1.id])

        // 2. Before `.rooms` resolves (or if unavailable), remote endpoints NEVER leak Viewer's local rooms,
        //    while local Host may safely fall back to its own environment WorkspaceRoomStore.
        #expect(AgentScheduleEditorView.resolvedAvailableRooms(
            endpointID: "pair-h2",
            loadedHostRooms: nil,
            localEnvironmentRooms: [r1]
        ).isEmpty)
        #expect(AgentScheduleEditorView.resolvedAvailableRooms(
            endpointID: "local",
            loadedHostRooms: nil,
            localEnvironmentRooms: [r1]
        ).map(\.id) == [r1.id])

        // Explicit empty authoritative response (`[]`) is respected even on local Host.
        #expect(AgentScheduleEditorView.resolvedAvailableRooms(
            endpointID: "local",
            loadedHostRooms: [],
            localEnvironmentRooms: [r1]
        ).isEmpty)

        // 3. Saved Room absent from current directory stays visible as a preserved picker tag (never blanked out).
        let existingWF = AgentScheduleWorkflowAction(
            definitionID: AgentWorkflowScenario.feature.presetID,
            definitionName: "Feature",
            expectedRevision: AgentWorkflowScenario.currentVersion,
            roomID: missingRoomID,
            roomName: "Archived-R2"
        )
        #expect(AgentScheduleEditorView.preservedUnavailableRoomTitle(
            selectedRoomID: r2.id.uuidString,
            availableRooms: [r2],
            existingAction: existingWF
        ) == nil)
        #expect(AgentScheduleEditorView.preservedUnavailableRoomTitle(
            selectedRoomID: missingRoomID.uuidString,
            availableRooms: [r2],
            existingAction: existingWF
        ) == "Archived-R2 (unavailable)")
        #expect(AgentScheduleEditorView.preservedUnavailableRoomTitle(
            selectedRoomID: UUID().uuidString,
            availableRooms: [r2],
            existingAction: existingWF
        ) != nil)
    }

    #if os(macOS)
        @Observable
        @MainActor
        fileprivate final class ReconnectEndpointState {
            var isConnected = true
            var hasSessionState = true
            var roomsPhase = 1
        }

        @Test
        @MainActor
        func f7bEditorWaitsForSessionStateAndReloadsCatalogOnDelayedReconnectWithoutReopening() async throws {
            _ = NSApplication.shared
            let h2HostID = UUID()
            let r2Initial = WorkspaceRoom(id: UUID(), name: "R2-Initial")
            let r2Recovered = WorkspaceRoom(id: UUID(), name: "R2-Recovered")
            let state = ReconnectEndpointState()

            var roomRequestCount = 0
            var catalogRequestCount = 0
            var prematureRequestsWhileUnready = 0

            let endpoint = AgentWorkflowEndpoint(
                id: "pair-h2",
                name: "QA-H2",
                connected: { state.isConnected },
                supported: { state.hasSessionState },
                ready: { state.hasSessionState },
                supportsRoomWorkflows: { state.hasSessionState },
                supportsSchedules: { state.hasSessionState },
                perform: { command in
                    if !state.hasSessionState {
                        prematureRequestsWhileUnready += 1
                    }
                    var resp = AgentWorkflowResponse(hostID: h2HostID)
                    switch command.operation {
                    case .catalog:
                        catalogRequestCount += 1
                        resp.instances = AgentWorkflowPage(items: [], nextOffset: nil)
                    case .definitions:
                        resp.definitions = AgentWorkflowPage(items: [], nextOffset: nil)
                    case .launchCatalog:
                        resp.launchCatalog = AgentWorkflowLaunchCatalog(engines: [], sessions: [])
                    default:
                        break
                    }
                    return resp
                },
                performSchedule: { command in
                    if !state.hasSessionState {
                        prematureRequestsWhileUnready += 1
                    }
                    if case .rooms = command.operation {
                        roomRequestCount += 1
                        let rooms = state.roomsPhase == 1 ? [r2Initial] : [r2Recovered]
                        return AgentScheduleResponse(hostID: h2HostID, hostTimeZoneID: "Asia/Shanghai", rooms: rooms)
                    }
                    return AgentScheduleResponse(hostID: h2HostID, hostTimeZoneID: "Asia/Shanghai")
                }
            )

            let existing = AgentSchedule(
                hostID: h2HostID,
                name: "H2 Workflow Timer",
                trigger: .daily(hour: 9, minute: 0),
                timeZoneID: "Asia/Shanghai",
                action: .startWorkflow(AgentScheduleWorkflowAction(
                    definitionID: AgentWorkflowScenario.feature.presetID,
                    definitionName: "Feature",
                    expectedRevision: AgentWorkflowScenario.currentVersion,
                    roomID: r2Initial.id,
                    roomName: r2Initial.name
                )),
                nextRunAt: Date().addingTimeInterval(3_600),
                createdAt: Date(),
                updatedAt: Date()
            )
            let editor = AgentScheduleEditorView(
                endpoint: endpoint,
                hostID: h2HostID,
                hostTimeZoneID: "Asia/Shanghai",
                existing: existing,
                onSaved: { _ in }
            )
            let window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 520, height: 640),
                styleMask: .titled,
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: editor)
            window.orderBack(nil)
            defer { window.close() }

            func waitUntil(_ condition: () -> Bool) async throws {
                for _ in 0..<100 {
                    if condition() { return }
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(condition())
            }

            // 1. Initial load runs once when ready.
            try await waitUntil { roomRequestCount == 1 && catalogRequestCount == 1 }
            #expect(prematureRequestsWhileUnready == 0)

            // 2. Disconnect H2 (`isConnected = false, hasSessionState = false`).
            state.isConnected = false
            state.hasSessionState = false
            try await Task.sleep(for: .milliseconds(60))
            #expect(roomRequestCount == 1 && catalogRequestCount == 1)

            // 3. Reconnect Hello arrives BEFORE SessionState (`isConnected = true, hasSessionState = false`):
            //    editor MUST NOT fire premature requests or clear catalog while `isReady == false`!
            state.roomsPhase = 2
            state.isConnected = true
            try await Task.sleep(for: .milliseconds(100))
            #expect(roomRequestCount == 1 && catalogRequestCount == 1)
            #expect(prematureRequestsWhileUnready == 0)

            // 4. Delayed SessionState finally arrives (`hasSessionState = true` -> `endpoint.isReady` flips true):
            //    editor automatically reloads BOTH `.rooms` and Workflow catalog WITHOUT closing/reopening!
            state.hasSessionState = true
            try await waitUntil { roomRequestCount == 2 && catalogRequestCount == 2 }
            #expect(prematureRequestsWhileUnready == 0)
        }

        private static func findAccessibilityElement(
            identifier: String,
            in root: Any
        ) -> NSObject? {
            var queue: [Any] = [root]
            var visited = Set<ObjectIdentifier>()
            var fallback: NSObject?
            while !queue.isEmpty {
                let current = queue.removeFirst()
                guard let object = current as? NSObject else { continue }
                let key = ObjectIdentifier(object)
                guard visited.insert(key).inserted else { continue }
                if let value = accessibilityAttribute("accessibilityIdentifier", from: object) as? String,
                   value == identifier {
                    let role = accessibilityAttribute("accessibilityRole", from: object) as? String
                    if object is NSButton || role == "AXButton" {
                        return object
                    }
                    fallback = fallback ?? object
                }
                if let children = accessibilityAttribute("accessibilityChildren", from: object) as? [Any] {
                    queue.append(contentsOf: children)
                }
                if let view = object as? NSView {
                    queue.append(contentsOf: view.subviews)
                }
                if let window = object as? NSWindow {
                    if let content = window.contentView {
                        queue.append(content)
                    }
                    if let toolbar = window.toolbar {
                        queue.append(contentsOf: toolbar.items.compactMap(\.view))
                    }
                    queue.append(contentsOf: window.sheets)
                }
            }
            return fallback
        }

        private static func accessibilityAttribute(_ name: String, from object: NSObject) -> Any? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }

        private static func pressAccessibilityElement(_ object: NSObject) -> Bool {
            if let button = object as? NSButton {
                button.performClick(nil)
                return true
            }
            let selector = NSSelectorFromString("accessibilityPerformPress")
            if object.responds(to: selector),
               let method = object.method(for: selector),
               unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(object, selector) {
                return true
            }
            var queue: [Any] = []
            if let view = object as? NSView {
                queue.append(contentsOf: view.subviews)
            }
            if let children = accessibilityAttribute("accessibilityChildren", from: object) as? [Any] {
                queue.append(contentsOf: children)
            }
            var visited = Set<ObjectIdentifier>([ObjectIdentifier(object)])
            while !queue.isEmpty {
                let current = queue.removeFirst()
                guard let child = current as? NSObject else { continue }
                guard visited.insert(ObjectIdentifier(child)).inserted else { continue }
                if let button = child as? NSButton {
                    button.performClick(nil)
                    return true
                }
                if child.responds(to: selector),
                   let method = child.method(for: selector),
                   unsafeBitCast(method, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(child, selector) {
                    return true
                }
                if let view = child as? NSView {
                    queue.append(contentsOf: view.subviews)
                }
                if let children = accessibilityAttribute("accessibilityChildren", from: child) as? [Any] {
                    queue.append(contentsOf: children)
                }
            }
            return false
        }

        @Observable
        @MainActor
        fileprivate final class DetailReconnectHarnessState {
            var isConnected = true
            var hasSessionState = true
            var serverSchedule: AgentSchedule
            var showCount = 0
            var updateCalls: [(expectedRevision: Int, enabled: Bool)] = []

            init(schedule: AgentSchedule) {
                self.serverSchedule = schedule
            }
        }

        @Test
        @MainActor
        func f7bDetailReloadDuringReconnectPreservesEditorRevisionBaselineAndRejectsStaleOverwrite() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let hostID = UUID()
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let agent = AgentWorkflowInstance(
                hostID: hostID,
                pluginID: "codex",
                processID: 501,
                processRuntimeID: "rt-501",
                workspacePane: WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%5",
                conversationID: "conv-501",
                displayName: "Worker",
                workingDirectory: "/work/app",
                capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let initialR1 = AgentSchedule(
                hostID: hostID,
                revision: 1,
                name: "Nightly Ping",
                enabled: true,
                trigger: .daily(hour: 9, minute: 0),
                timeZoneID: "Asia/Shanghai",
                action: .sendAgentMessage(AgentScheduleMessageAction(
                    agentID: agent.agentID,
                    displayName: agent.displayName,
                    expectedPluginID: agent.pluginID,
                    expectedConversationID: agent.conversationID,
                    expectedWorkingDirectory: agent.workingDirectory,
                    text: "Ping"
                )),
                nextRunAt: now.addingTimeInterval(3_600),
                createdAt: now,
                updatedAt: now
            )
            let state = DetailReconnectHarnessState(schedule: initialR1)

            let endpoint = AgentWorkflowEndpoint(
                id: "pair-h2",
                name: "QA-H2",
                connected: { state.isConnected },
                supported: { state.hasSessionState },
                ready: { state.hasSessionState },
                supportsRoomWorkflows: { state.hasSessionState },
                supportsSchedules: { state.hasSessionState },
                perform: { command in
                    var resp = AgentWorkflowResponse(hostID: hostID)
                    switch command.operation {
                    case .catalog:
                        resp.instances = AgentWorkflowPage(items: [agent], nextOffset: nil)
                    case .definitions:
                        resp.definitions = AgentWorkflowPage(items: [], nextOffset: nil)
                    case .launchCatalog:
                        resp.launchCatalog = AgentWorkflowLaunchCatalog(engines: [], sessions: [])
                    default:
                        break
                    }
                    return resp
                },
                performSchedule: { command in
                    switch command.operation {
                    case .show:
                        state.showCount += 1
                        return AgentScheduleResponse(hostID: hostID, hostTimeZoneID: "Asia/Shanghai", schedule: state.serverSchedule)
                    case .rooms:
                        return AgentScheduleResponse(hostID: hostID, hostTimeZoneID: "Asia/Shanghai", rooms: [])
                    case let .update(_, expectedRevision, draft):
                        state.updateCalls.append((expectedRevision, draft.enabled))
                        guard expectedRevision == state.serverSchedule.revision else {
                            throw AgentScheduleError("Revision conflict", code: "revision_conflict")
                        }
                        var updated = state.serverSchedule
                        updated.revision += 1
                        updated.name = draft.name
                        updated.enabled = draft.enabled
                        state.serverSchedule = updated
                        return AgentScheduleResponse(hostID: hostID, hostTimeZoneID: "Asia/Shanghai", schedule: updated)
                    default:
                        return AgentScheduleResponse(hostID: hostID, hostTimeZoneID: "Asia/Shanghai")
                    }
                }
            )

            let nav = AgentWorkflowNavigation()
            let detail = AgentScheduleDetailView(
                endpoint: endpoint,
                hostID: hostID,
                scheduleID: initialR1.id,
                openAgent: { _ in },
                navigation: nav
            )
            let window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 640, height: 760),
                styleMask: .titled,
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: NavigationStack { detail })
            window.orderBack(nil)
            defer { window.close() }

            func waitUntil(_ condition: () -> Bool) async throws {
                for _ in 0..<150 {
                    if condition() { return }
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(condition())
            }

            // 1. Detail loads enabled r1; open editor sheet from Detail toolbar.
            try await waitUntil { state.showCount == 1 && Self.findAccessibilityElement(identifier: "schedule-detail-edit", in: window) != nil }
            let editButton = try #require(Self.findAccessibilityElement(identifier: "schedule-detail-edit", in: window))
            #expect(Self.pressAccessibilityElement(editButton))
            try await waitUntil { Self.findAccessibilityElement(identifier: "schedule-editor-save", in: window) != nil }

            // 2. While editor remains open, Viewer disconnects and another client disables the schedule -> r2.
            state.isConnected = false
            state.hasSessionState = false
            var disabledR2 = initialR1
            disabledR2.revision = 2
            disabledR2.enabled = false
            state.serverSchedule = disabledR2
            try await Task.sleep(for: .milliseconds(60))

            // 3. Viewer reconnects and becomes ready -> Detail automatically reloads r2 behind the open editor!
            state.isConnected = true
            state.hasSessionState = true
            try await waitUntil { state.showCount >= 2 }

            // 4. Saving the stale r1 draft MUST send expectedRevision == 1 (NEVER silently upgraded to 2!),
            //    hitting revision_conflict and leaving r2 disabled intact!
            let saveButton = try #require(Self.findAccessibilityElement(identifier: "schedule-editor-save", in: window))
            #expect(Self.pressAccessibilityElement(saveButton))
            try await waitUntil { state.updateCalls.count == 1 }
            #expect(state.updateCalls[0].expectedRevision == 1)
            #expect(state.updateCalls[0].enabled == true)
            #expect(state.serverSchedule.revision == 2)
            #expect(state.serverSchedule.enabled == false)
            try await waitUntil { Self.findAccessibilityElement(identifier: "schedule-editor-error", in: window) != nil }

            // 5. Preserved path: closing the conflicted sheet and reopening Edit uses the refreshed r2 baseline,
            //    so an unconflicted save succeeds and advances to r3 cleanly.
            let cancelButton = try #require(Self.findAccessibilityElement(identifier: "schedule-editor-cancel", in: window))
            #expect(Self.pressAccessibilityElement(cancelButton))
            try await waitUntil { window.sheets.isEmpty }
            let editAgain = try #require(Self.findAccessibilityElement(identifier: "schedule-detail-edit", in: window))
            #expect(Self.pressAccessibilityElement(editAgain))
            try await waitUntil { Self.findAccessibilityElement(identifier: "schedule-editor-save", in: window) != nil }
            let saveFresh = try #require(Self.findAccessibilityElement(identifier: "schedule-editor-save", in: window))
            #expect(Self.pressAccessibilityElement(saveFresh))
            try await waitUntil { state.updateCalls.count == 2 && window.sheets.isEmpty }
            #expect(state.updateCalls[1].expectedRevision == 2)
            #expect(state.updateCalls[1].enabled == false)
            #expect(state.serverSchedule.revision == 3)
        }

        @Test
        @MainActor
        func f7aLocalEditorRefreshesRoomsWhenRoomStorageSwitchesOrRecoversWhileRemoteStaysIsolated() async throws {
            _ = NSApplication.shared
            let h1HostID = UUID()
            let h2HostID = UUID()
            let r2Local = WorkspaceRoom(id: UUID(), name: "R2-Local")
            let r1Remote = WorkspaceRoom(id: UUID(), name: "R1-Primary")
            let r1Recovered = WorkspaceRoom(id: UUID(), name: "R1-Recovered")

            final class RemoteRoomBox: @unchecked Sendable {
                var online = true
                var revision = 1
            }
            let remoteBox = RemoteRoomBox()
            let roomStore = WorkspaceRoomStore(
                cacheDirectory: nil,
                localHostTransport: WorkspaceRoomHostTransport { _ in
                    WorkspaceRoomsResponse(hostID: h2HostID, snapshot: WorkspaceRoomsSnapshot(revision: 1, rooms: [r2Local]))
                },
                remoteHostTransportProvider: { pairID in
                    guard pairID == "pair-h1" else { return nil }
                    return WorkspaceRoomHostTransport { _ in
                        guard remoteBox.online else {
                            throw WorkspaceRoomError(code: .offline, message: "H1 offline")
                        }
                        let rev = remoteBox.revision
                        let rooms = rev == 1 ? [r1Remote] : [r1Recovered]
                        return WorkspaceRoomsResponse(hostID: h1HostID, snapshot: WorkspaceRoomsSnapshot(revision: rev, rooms: rooms))
                    }
                }
            )
            roomStore.configureSource(.localHost(hostID: h2HostID))
            _ = await roomStore.refresh(forceFresh: true)

            var fetchedRoomsBatches: [[UUID]] = []
            let localEndpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac (H2)",
                connected: { true },
                supported: { true },
                ready: { true },
                supportsRoomWorkflows: { true },
                supportsSchedules: { true },
                perform: { command in
                    var resp = AgentWorkflowResponse(hostID: h2HostID)
                    switch command.operation {
                    case .catalog: resp.instances = AgentWorkflowPage(items: [], nextOffset: nil)
                    case .definitions: resp.definitions = AgentWorkflowPage(items: [], nextOffset: nil)
                    case .launchCatalog: resp.launchCatalog = AgentWorkflowLaunchCatalog(engines: [], sessions: [])
                    default: break
                    }
                    return resp
                },
                performSchedule: { command in
                    if case .rooms = command.operation {
                        let rooms = roomStore.rooms
                        fetchedRoomsBatches.append(rooms.map(\.id))
                        return AgentScheduleResponse(hostID: h2HostID, hostTimeZoneID: "Asia/Shanghai", rooms: rooms)
                    }
                    return AgentScheduleResponse(hostID: h2HostID, hostTimeZoneID: "Asia/Shanghai")
                }
            )

            // Preserved path: remote Host task ID ignores Viewer's local roomStore changes completely!
            let remoteTaskBefore = AgentScheduleEditorView.hostRoomsTaskID(
                endpointID: "pair-h2",
                hostID: h2HostID,
                isReady: true,
                roomStore: roomStore
            )

            let editor = AgentScheduleEditorView(
                endpoint: localEndpoint,
                hostID: h2HostID,
                hostTimeZoneID: "Asia/Shanghai",
                existing: nil,
                onSaved: { _ in }
            ).environment(roomStore)

            let window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 520, height: 640),
                styleMask: .titled,
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: editor)
            window.orderBack(nil)
            defer { window.close() }

            func waitUntil(_ condition: () -> Bool) async throws {
                for _ in 0..<150 {
                    if condition() { return }
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(condition())
            }

            // 1. Initial load sees H2's local room R2-Local.
            try await waitUntil { fetchedRoomsBatches.count == 1 }
            #expect(fetchedRoomsBatches[0] == [r2Local.id])

            // 2. Main window switches Room Storage from local H2 to remote primary H1 -> open local editor re-fetches automatically!
            roomStore.configureSource(.primaryRemoteHost(pairID: "pair-h1", hostID: h1HostID, hostName: "H1"))
            _ = await roomStore.refresh(forceFresh: true)
            try await waitUntil { fetchedRoomsBatches.last == [r1Remote.id] }

            // 3. Remote primary storage H1 goes offline (read-only cache) then recovers with updated rooms -> re-fetches automatically!
            remoteBox.online = false
            _ = await roomStore.refresh(forceFresh: true)
            remoteBox.online = true
            remoteBox.revision = 2
            _ = await roomStore.refresh(forceFresh: true)
            try await waitUntil { fetchedRoomsBatches.last == [r1Recovered.id] }

            // Verify remote Host task ID stayed completely invariant throughout Viewer's roomStore switches!
            let remoteTaskAfter = AgentScheduleEditorView.hostRoomsTaskID(
                endpointID: "pair-h2",
                hostID: h2HostID,
                isReady: true,
                roomStore: roomStore
            )
            #expect(remoteTaskBefore == remoteTaskAfter)
        }

        @Test
        @MainActor
        func f7aCancelledRoomsFetchDoesNotClearOrClobberCrossHostRoomCandidates() async throws {
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let h1HostID = UUID()
            let h2HostID = UUID()
            let sharedRoomID = UUID()
            let feature = AgentWorkflowScenario.feature
            let now = Date(timeIntervalSince1970: 1_800_000_000)

            let localDev = AgentWorkflowInstance(
                hostID: h2HostID,
                pluginID: "codex",
                processID: 601,
                processRuntimeID: "rt-601",
                workspacePane: WorkspacePaneIdentity(serverID: "srv-h2", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%1",
                conversationID: "conv-601",
                displayName: "Local Dev",
                workingDirectory: "/work/shared",
                capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            let remoteReviewer = AgentWorkflowInstance(
                hostID: h1HostID,
                pluginID: "codex",
                processID: 602,
                processRuntimeID: "rt-602",
                workspacePane: WorkspacePaneIdentity(serverID: "srv-h1", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                paneID: "%2",
                conversationID: "conv-602",
                displayName: "Remote Reviewer",
                workingDirectory: "/work/shared",
                capabilities: AgentWorkflowCapabilities(maximumInputBytes: 256 * 1_024),
                readiness: .ready
            )
            // Keep remoteReviewer ONLY in `.roomCatalog` (not in local snapshot members) so Save validation
            // depends strictly on `loadedRoomCatalog` remaining intact!
            let sharedRoomV1 = WorkspaceRoom(id: sharedRoomID, name: "Cross-Host QA", members: [])
            let sharedRoomV2 = WorkspaceRoom(id: sharedRoomID, name: "Cross-Host QA", members: [])

            final class InterleaveBox: @unchecked Sendable {
                var storeRevision = 1
                var roomsCallCount = 0
                var roomCatalogCallCount = 0
                var saveSucceeded = false
                var holdRoomsOnCall: Int?
                var heldRoomsCont: CheckedContinuation<Void, Never>?
                var holdCatalogOnCall: Int?
                var heldCatalogCont: CheckedContinuation<Void, Never>?
            }
            let box = InterleaveBox()
            box.holdRoomsOnCall = 1

            let roomStore = WorkspaceRoomStore(
                cacheDirectory: nil,
                localHostTransport: WorkspaceRoomHostTransport { _ in
                    let rev = box.storeRevision
                    let room = rev == 1 ? sharedRoomV1 : sharedRoomV2
                    return WorkspaceRoomsResponse(hostID: h2HostID, snapshot: WorkspaceRoomsSnapshot(revision: rev, rooms: [room]))
                },
                remoteHostTransportProvider: { _ in nil }
            )
            roomStore.configureSource(.localHost(hostID: h2HostID))
            _ = await roomStore.refresh(forceFresh: true)

            let localEndpoint = AgentWorkflowEndpoint(
                id: "local",
                name: "This Mac (H2)",
                connected: { true },
                supported: { true },
                ready: { true },
                supportsRoomWorkflows: { true },
                supportsSchedules: { true },
                perform: { command in
                    var resp = AgentWorkflowResponse(hostID: h2HostID)
                    switch command.operation {
                    case .catalog:
                        resp.instances = AgentWorkflowPage(items: [localDev], nextOffset: nil)
                    case .definitions:
                        let preset = try feature.builtInDefinition(hostID: h2HostID)
                        resp.definitions = AgentWorkflowPage(items: [AgentWorkflowDefinitionSummary(preset)], nextOffset: nil)
                    case .launchCatalog:
                        resp.launchCatalog = AgentWorkflowLaunchCatalog(engines: [], sessions: [])
                    case .roomCatalog:
                        box.roomCatalogCallCount += 1
                        if box.holdCatalogOnCall == box.roomCatalogCallCount {
                            box.holdCatalogOnCall = nil
                            await withCheckedContinuation { cont in
                                box.heldCatalogCont = cont
                            }
                        }
                        resp.roomCatalog = AgentWorkflowRoomCatalog(
                            roomID: sharedRoomID,
                            instances: [localDev, remoteReviewer],
                            hosts: []
                        )
                    default:
                        break
                    }
                    return resp
                },
                performSchedule: { command in
                    switch command.operation {
                    case .rooms:
                        box.roomsCallCount += 1
                        if box.holdRoomsOnCall == box.roomsCallCount {
                            box.holdRoomsOnCall = nil
                            await withCheckedContinuation { cont in
                                box.heldRoomsCont = cont
                            }
                        }
                        return AgentScheduleResponse(hostID: h2HostID, hostTimeZoneID: "Asia/Shanghai", rooms: [sharedRoomV2])
                    case let .update(id, expectedRevision, draft):
                        box.saveSucceeded = true
                        let updated = AgentSchedule(
                            id: id,
                            hostID: h2HostID,
                            revision: expectedRevision + 1,
                            name: draft.name,
                            enabled: draft.enabled,
                            trigger: draft.trigger,
                            timeZoneID: "Asia/Shanghai",
                            action: .startWorkflow(AgentScheduleWorkflowAction(
                                definitionID: feature.presetID,
                                definitionName: "Feature",
                                expectedRevision: AgentWorkflowScenario.currentVersion,
                                roomID: sharedRoomID,
                                roomName: "Cross-Host QA",
                                roleBindings: [feature.leadRoleID: localDev.target, feature.reviewerRoleID: remoteReviewer.target]
                            )),
                            nextRunAt: now.addingTimeInterval(3_600),
                            createdAt: now,
                            updatedAt: now
                        )
                        return AgentScheduleResponse(hostID: h2HostID, hostTimeZoneID: "Asia/Shanghai", schedule: updated)
                    default:
                        return AgentScheduleResponse(hostID: h2HostID, hostTimeZoneID: "Asia/Shanghai")
                    }
                }
            )

            // Existing schedule edits `commit` (structural edit) so `validationError` enforces that
            // `remoteReviewer` is present in `loadedRoomCatalog` before enabling Save!
            let existing = AgentSchedule(
                hostID: h2HostID,
                revision: 1,
                name: "Cross-Host Feature",
                trigger: .daily(hour: 9, minute: 30),
                timeZoneID: "Asia/Shanghai",
                action: .startWorkflow(AgentScheduleWorkflowAction(
                    definitionID: feature.presetID,
                    definitionName: "Feature",
                    expectedRevision: AgentWorkflowScenario.currentVersion,
                    presetOptions: AgentWorkflowPresetOptions(commit: false),
                    roomID: sharedRoomID,
                    roomName: "Cross-Host QA",
                    roleBindings: [feature.leadRoleID: localDev.target, feature.reviewerRoleID: remoteReviewer.target]
                )),
                nextRunAt: now.addingTimeInterval(3_600),
                createdAt: now,
                updatedAt: now
            )

            let editor = AgentScheduleEditorView(
                endpoint: localEndpoint,
                hostID: h2HostID,
                hostTimeZoneID: "Asia/Shanghai",
                existing: existing,
                onSaved: { _ in }
            ).environment(roomStore)

            let window = NSWindow(
                contentRect: NSRect(x: -10_000, y: -10_000, width: 560, height: 760),
                styleMask: .titled,
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: editor)
            window.orderBack(nil)
            defer { window.close() }

            func waitUntil(_ condition: () -> Bool) async throws {
                for _ in 0..<150 {
                    if condition() { return }
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(condition())
            }

            // Subcase A: Task B finishes `.rooms` AND `.roomCatalog` BEFORE cancelled Task A's `.rooms` resumes.
            try await waitUntil { box.roomsCallCount == 1 && box.heldRoomsCont != nil }
            let catalogCountBeforeB = box.roomCatalogCallCount
            box.storeRevision = 2
            _ = await roomStore.refresh(forceFresh: true)
            try await waitUntil { box.roomsCallCount == 2 && box.roomCatalogCallCount > catalogCountBeforeB }
            let catalogCountAfterB = box.roomCatalogCallCount

            // Release cancelled Task A's stale `.rooms` response AFTER Task B already loaded remoteReviewer!
            box.heldRoomsCont?.resume()
            box.heldRoomsCont = nil
            try await Task.sleep(for: .milliseconds(80))
            #expect(box.roomCatalogCallCount == catalogCountAfterB)

            // Verify Reviewer picker positively shows `Remote Reviewer` (not `(offline)`).
            let reviewerPickerAfterA = try #require(
                Self.findAccessibilityElement(identifier: "schedule-editor-role-\(feature.reviewerRoleID.uuidString)", in: window)
            )
            let pickerTitleAfterA = (Self.accessibilityAttribute("accessibilityTitle", from: reviewerPickerAfterA) as? String)
                ?? (Self.accessibilityAttribute("accessibilityValue", from: reviewerPickerAfterA) as? String)
                ?? ""
            #expect(pickerTitleAfterA.contains("Remote Reviewer"))
            #expect(!pickerTitleAfterA.contains("(offline)"))

            // Subcase B: Cancelled Task C's `.rooms` resumes WHILE newer Task D's `.roomCatalog` is still in-flight!
            box.holdRoomsOnCall = 3
            box.storeRevision = 3
            _ = await roomStore.refresh(forceFresh: true)
            try await waitUntil { box.roomsCallCount == 3 && box.heldRoomsCont != nil }

            box.holdCatalogOnCall = box.roomCatalogCallCount + 1
            box.storeRevision = 4
            _ = await roomStore.refresh(forceFresh: true)
            try await waitUntil { box.roomsCallCount == 4 && box.heldCatalogCont != nil }
            let catalogCountDuringD = box.roomCatalogCallCount

            // Release cancelled Task C's `.rooms` while Task D's `.roomCatalog` is suspended in-flight.
            box.heldRoomsCont?.resume()
            box.heldRoomsCont = nil
            try await Task.sleep(for: .milliseconds(80))
            #expect(box.roomCatalogCallCount == catalogCountDuringD)

            // Now release Task D's `.roomCatalog` -> cross-Host `remoteReviewer` lands intact (not clobbered by C)!
            box.heldCatalogCont?.resume()
            box.heldCatalogCont = nil
            try await Task.sleep(for: .milliseconds(80))

            let reviewerPickerAfterD = try #require(
                Self.findAccessibilityElement(identifier: "schedule-editor-role-\(feature.reviewerRoleID.uuidString)", in: window)
            )
            let pickerTitleAfterD = (Self.accessibilityAttribute("accessibilityTitle", from: reviewerPickerAfterD) as? String)
                ?? (Self.accessibilityAttribute("accessibilityValue", from: reviewerPickerAfterD) as? String)
                ?? ""
            #expect(pickerTitleAfterD.contains("Remote Reviewer"))
            #expect(!pickerTitleAfterD.contains("(offline)"))

            let saveButton = try #require(Self.findAccessibilityElement(identifier: "schedule-editor-save", in: window))
            #expect(Self.pressAccessibilityElement(saveButton))
            try await waitUntil { box.saveSucceeded }
        }

        @Test
        @MainActor
        func f8CustomAuthorizationDurationAndSiblingPickerFallbacksRenderAndSaveCleanly() async throws {
            // 1. Unit assertions for custom/preset authorization duration options & formatting.
            #expect(AgentScheduleEditorView.authorizationDurationOptions(selected: 3_600, baseline: nil) == [900, 3_600, 14_400, 86_400])
            #expect(AgentScheduleEditorView.authorizationDurationOptions(selected: 1_800, baseline: 1_800) == [900, 1_800, 3_600, 14_400, 86_400])
            // Changing selection away from custom baseline preserves baseline option in menu so user can switch back before saving.
            #expect(AgentScheduleEditorView.authorizationDurationOptions(selected: 3_600, baseline: 1_800) == [900, 1_800, 3_600, 14_400, 86_400])
            #expect(AgentScheduleEditorView.formatAuthorizationDuration(60) == "1 minute")
            #expect(AgentScheduleEditorView.formatAuthorizationDuration(90) == "1 minute 30 seconds")
            #expect(AgentScheduleEditorView.formatAuthorizationDuration(900) == "15 minutes")
            #expect(AgentScheduleEditorView.formatAuthorizationDuration(1_800) == "30 minutes")
            #expect(AgentScheduleEditorView.formatAuthorizationDuration(3_600) == "1 hour")
            #expect(AgentScheduleEditorView.formatAuthorizationDuration(5_400) == "1 hour 30 minutes")
            #expect(AgentScheduleEditorView.formatAuthorizationDuration(14_400) == "4 hours")
            #expect(AgentScheduleEditorView.formatAuthorizationDuration(86_400) == "24 hours")
            #expect(AgentScheduleEditorView.formatAuthorizationDuration(172_800) == "2 days")

            // 2. Unit assertions for sibling missing-tag picker helpers (Target Agent, Workflow, Engine).
            let hostID = UUID()
            let offlineAgentID = AgentID(hostID: hostID, paneID: UUID())
            let savedMessageAction = AgentScheduleMessageAction(
                agentID: offlineAgentID,
                displayName: "Night Worker",
                expectedPluginID: "codex",
                expectedConversationID: "conv-901",
                expectedWorkingDirectory: "/work/app",
                text: "Check status"
            )
            #expect(
                AgentScheduleEditorView.preservedUnavailableAgentTitle(
                    selectedAgentID: offlineAgentID.rawValue,
                    availableAgents: [],
                    existingAction: savedMessageAction
                ) == "Night Worker (offline)"
            )
            #expect(
                AgentScheduleEditorView.preservedUnavailableAgentTitle(
                    selectedAgentID: "",
                    availableAgents: [],
                    existingAction: savedMessageAction
                ) == nil
            )

            let missingWorkflowID = UUID()
            let savedWorkflowAction = AgentScheduleWorkflowAction(
                definitionID: missingWorkflowID,
                definitionName: "Custom Release",
                expectedRevision: 2,
                roomID: UUID(),
                roomName: "Ops"
            )
            #expect(
                AgentScheduleEditorView.preservedUnavailableWorkflowTitle(
                    selectedWorkflowID: missingWorkflowID,
                    availableWorkflows: [],
                    existingAction: savedWorkflowAction
                ) == "Custom Release (unavailable)"
            )
            #expect(
                AgentScheduleEditorView.preservedUnavailableWorkflowTitle(
                    selectedWorkflowID: nil,
                    availableWorkflows: [],
                    existingAction: savedWorkflowAction
                ) == nil
            )
            #expect(
                AgentScheduleEditorView.enginePickerOptions(
                    availableEngines: ["codex", "claude-code"],
                    selectedPluginID: "omp"
                ) == ["omp", "codex", "claude-code"]
            )
            #expect(
                AgentScheduleEditorView.enginePickerOptions(
                    availableEngines: ["codex", "claude-code"],
                    selectedPluginID: "codex"
                ) == ["codex", "claude-code"]
            )

            // 3. Real mounted editor check for F8 (1,800s CLI-created timer -> displays "30 minutes" & saves 1,800s)
            //    plus preserved path (3,600s standard preset -> displays "1 hour" & saves 3,600s)
            //    plus sibling offline-engine fallback tag in real mounted Form.
            _ = NSApplication.shared
            NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
            let feature = AgentWorkflowScenario.feature
            let room = WorkspaceRoom(id: UUID(), name: "QA-Room")
            let now = Date(timeIntervalSince1970: 1_800_000_000)

            func mountAndVerifyWorkflowAuthWindow(
                authDurationSeconds: Int,
                expectedDisplayTitle: String,
                expectedMenuCount: Int,
                customEngineID: String? = nil
            ) async throws {
                final class CaptureBox: @unchecked Sendable {
                    var catalogLoaded = false
                    var savedAuthSeconds: Int?
                }
                let box = CaptureBox()
                var launchSpecs: [UUID: AgentWorkflowAgentLaunchSpec] = [:]
                if let customEngineID {
                    launchSpecs[feature.leadRoleID] = AgentWorkflowAgentLaunchSpec(
                        pluginID: customEngineID,
                        destination: .newRoom,
                        workingDirectory: "/work/app"
                    )
                }
                let existing = AgentSchedule(
                    hostID: hostID,
                    revision: 1,
                    name: "Auth Window Check",
                    trigger: .daily(hour: 9, minute: 0),
                    timeZoneID: "Asia/Shanghai",
                    action: .startWorkflow(AgentScheduleWorkflowAction(
                        definitionID: feature.presetID,
                        definitionName: "Feature",
                        expectedRevision: AgentWorkflowScenario.currentVersion,
                        roomID: room.id,
                        roomName: room.name,
                        roleLaunchSpecs: launchSpecs,
                        authorizationDurationSeconds: authDurationSeconds
                    )),
                    nextRunAt: now.addingTimeInterval(3_600),
                    createdAt: now,
                    updatedAt: now
                )
                let endpoint = AgentWorkflowEndpoint(
                    id: "local",
                    name: "This Mac",
                    connected: { true },
                    supported: { true },
                    ready: { true },
                    supportsRoomWorkflows: { true },
                    supportsSchedules: { true },
                    perform: { command in
                        var resp = AgentWorkflowResponse(hostID: hostID)
                        switch command.operation {
                        case .catalog:
                            resp.instances = AgentWorkflowPage(items: [], nextOffset: nil)
                        case .definitions:
                            let preset = try feature.builtInDefinition(hostID: hostID)
                            resp.definitions = AgentWorkflowPage(items: [AgentWorkflowDefinitionSummary(preset)], nextOffset: nil)
                            box.catalogLoaded = true
                        case .launchCatalog:
                            resp.launchCatalog = AgentWorkflowLaunchCatalog(
                                engines: [
                                    AgentWorkflowLaunchCatalog.Engine(id: "codex", name: "Codex"),
                                    AgentWorkflowLaunchCatalog.Engine(id: "claude-code", name: "Claude Code"),
                                ],
                                sessions: []
                            )
                        case .roomCatalog:
                            resp.roomCatalog = AgentWorkflowRoomCatalog(roomID: room.id, instances: [], hosts: [])
                        default:
                            break
                        }
                        return resp
                    },
                    performSchedule: { command in
                        switch command.operation {
                        case .rooms:
                            return AgentScheduleResponse(hostID: hostID, hostTimeZoneID: "Asia/Shanghai", rooms: [room])
                        case let .update(id, expectedRevision, draft):
                            if case let .startWorkflow(_, _, _, _, _, _, savedAuth, _, _, _) = draft.action {
                                box.savedAuthSeconds = savedAuth
                            }
                            let updated = AgentSchedule(
                                id: id,
                                hostID: hostID,
                                revision: expectedRevision + 1,
                                name: draft.name,
                                enabled: draft.enabled,
                                trigger: draft.trigger,
                                timeZoneID: "Asia/Shanghai",
                                action: existing.action,
                                nextRunAt: now.addingTimeInterval(3_600),
                                createdAt: now,
                                updatedAt: now
                            )
                            return AgentScheduleResponse(hostID: hostID, hostTimeZoneID: "Asia/Shanghai", schedule: updated)
                        default:
                            return AgentScheduleResponse(hostID: hostID, hostTimeZoneID: "Asia/Shanghai")
                        }
                    }
                )
                let editor = AgentScheduleEditorView(
                    endpoint: endpoint,
                    hostID: hostID,
                    hostTimeZoneID: "Asia/Shanghai",
                    existing: existing,
                    onSaved: { _ in }
                )
                let window = NSWindow(
                    contentRect: NSRect(x: -10_000, y: -10_000, width: 560, height: 760),
                    styleMask: .titled,
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: editor)
                window.orderBack(nil)
                defer { window.close() }

                func waitUntil(_ condition: () -> Bool) async throws {
                    for _ in 0..<150 {
                        if condition() {
                            return
                        }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    #expect(condition())
                }

                try await waitUntil {
                    box.catalogLoaded && Self.findAccessibilityElement(identifier: "schedule-editor-auth-window", in: window) != nil
                }
                let authPicker = try #require(Self.findAccessibilityElement(identifier: "schedule-editor-auth-window", in: window))
                let authTitle = (Self.accessibilityAttribute("accessibilityTitle", from: authPicker) as? String)
                    ?? (Self.accessibilityAttribute("accessibilityValue", from: authPicker) as? String)
                    ?? ""
                #expect(authTitle == expectedDisplayTitle)
                if let popUp = authPicker as? NSPopUpButton {
                    #expect(popUp.selectedItem?.title == expectedDisplayTitle)
                    #expect(popUp.itemTitles.count == expectedMenuCount)
                    #expect(popUp.itemTitles.contains(expectedDisplayTitle))
                }

                if let customEngineID {
                    let enginePicker = try #require(
                        Self.findAccessibilityElement(
                            identifier: "schedule-editor-role-engine-\(feature.leadRoleID.uuidString)",
                            in: window
                        )
                    )
                    let engineTitle = (Self.accessibilityAttribute("accessibilityTitle", from: enginePicker) as? String)
                        ?? (Self.accessibilityAttribute("accessibilityValue", from: enginePicker) as? String)
                        ?? ""
                    #expect(engineTitle == customEngineID)
                }

                let saveButton = try #require(Self.findAccessibilityElement(identifier: "schedule-editor-save", in: window))
                #expect(Self.pressAccessibilityElement(saveButton))
                try await waitUntil { box.savedAuthSeconds != nil }
                #expect(box.savedAuthSeconds == authDurationSeconds)
            }

            // Reported F8 case (1,800s -> "30 minutes", 5 menu items) + sibling non-catalog engine ("omp").
            try await mountAndVerifyWorkflowAuthWindow(
                authDurationSeconds: 1_800,
                expectedDisplayTitle: "30 minutes",
                expectedMenuCount: 5,
                customEngineID: "omp"
            )
            // Preserved standard preset path (3,600s -> "1 hour", 4 menu items).
            try await mountAndVerifyWorkflowAuthWindow(
                authDurationSeconds: 3_600,
                expectedDisplayTitle: "1 hour",
                expectedMenuCount: 4
            )
        }
    #endif

    // MARK: - F6 (TC36): Extract real bundled CLI API doc example & verify AgentWorkflowAgentLaunchSpec decoding

    @Test
    func f6CLIAPIDocRoleLaunchSpecExampleDecodesAndValidates() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let docURL = packageRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("CtrlxServerFeature")
            .appendingPathComponent("Resources")
            .appendingPathComponent("ctrlx-cli-api.md")
        let markdown = try String(contentsOf: docURL, encoding: .utf8)
        let prefix = "--role-launch-specs-json '"
        guard let startRange = markdown.range(of: prefix),
              let endIndex = markdown[startRange.upperBound...].firstIndex(of: "'") else {
            Issue.record("Could not find --role-launch-specs-json example in ctrlx-cli-api.md")
            return
        }
        let rawTemplate = String(markdown[startRange.upperBound..<endIndex])
        let roleID = UUID()
        // Substitute ONLY placeholder values (ROLE_UUID and "..."); required fields like `destination` must come from the real doc!
        let populated = rawTemplate
            .replacingOccurrences(of: "ROLE_UUID", with: roleID.uuidString)
            .replacingOccurrences(of: "\"pluginID\":\"...\"", with: "\"pluginID\":\"codex\"")
            .replacingOccurrences(of: "\"workingDirectory\":\"...\"", with: "\"workingDirectory\":\"/tmp/project\"")
        let decoded = try JSONDecoder().decode([String: AgentWorkflowAgentLaunchSpec].self, from: Data(populated.utf8))
        let spec = try #require(decoded[roleID.uuidString])
        try spec.validate()
        #expect(spec.pluginID == "codex")
        #expect(spec.destination == .newRoom)
        #expect(spec.workingDirectory == "/tmp/project")
    }
}

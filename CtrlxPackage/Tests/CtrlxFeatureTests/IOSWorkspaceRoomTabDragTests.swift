import CtrlxCommon
import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxFeature

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct IOSWorkspaceRoomTabDragTests {
    private struct Fixture {
        let roomID = UUID()
        let hostA = UUID()
        let hostB = UUID()
        let sessionA = UUID()
        let sessionB = UUID()
        let devRoute: WorkspaceRoomPaneRoute
        let doc: WorkspaceRoomResourceEntry
        let admin: WorkspaceRoomResourceEntry
        let preview: WorkspaceRoomResourceEntry
        let sharedFile: WorkspaceRoomResourceEntry
        let privateFile: WorkspaceRoomResourceEntry

        init() {
            devRoute = WorkspaceRoomPaneRoute(
                agentID: AgentID(hostID: hostA, paneID: UUID()),
                host: .local, hostID: hostA, hostDisplayName: "Mac A", title: "Dev", isOnline: true
            )
            doc = WorkspaceRoomResourceEntry(
                id: .init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()),
                pairID: "pair-a", hostDisplayName: "Mac A", sessionName: "main", title: "Docs"
            )
            admin = WorkspaceRoomResourceEntry(
                id: .init(hostID: hostA, sessionID: sessionA, kind: .browser, tabID: UUID()),
                pairID: "pair-a", hostDisplayName: "Mac A", sessionName: "main", title: "Admin"
            )
            preview = WorkspaceRoomResourceEntry(
                id: .init(hostID: hostB, sessionID: sessionB, kind: .browser, tabID: UUID()),
                pairID: "pair-b", hostDisplayName: "Mac B", sessionName: "main", title: "Preview"
            )
            sharedFile = WorkspaceRoomResourceEntry(
                id: .init(hostID: hostA, sessionID: sessionA, kind: .files, tabID: UUID()),
                pairID: "pair-a", hostDisplayName: "Mac A", sessionName: "main", title: "Repo"
            )
            privateFile = WorkspaceRoomResourceEntry(
                id: .init(hostID: hostA, sessionID: sessionA, kind: .files, tabID: UUID()),
                pairID: "pair-a", hostDisplayName: "Mac A", sessionName: "main", title: "Local File", isPrivate: true
            )
        }

        func strip(includePrivate: Bool = false, layout: WorkspaceRoomTabLayout? = nil) -> WorkspaceRoomTabStrip {
            let resources = includePrivate
                ? [sharedFile, privateFile, doc, admin, preview]
                : [sharedFile, doc, admin, preview]
            return WorkspaceRoomTabStrip(routes: [devRoute], resources: resources, layout: layout)
        }
    }

    @Test("Dropping an Agent onto an automatic Browser header merges ONLY the displayed member, leaving others in Browser")
    func singleMemberMergeOntoAutomaticBrowserHeader() throws {
        let f = Fixture()
        let strip = f.strip()
        let browserEntry = try #require(strip.entries.first(where: { $0.resourceKind == .browser }))
        let mergeTargets = strip.mergeTargets(
            for: browserEntry,
            selected: .agent(f.devRoute.agentID),
            lastSelected: f.preview.tabRef
        )
        #expect(mergeTargets == [f.preview.tabRef])

        let drop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: true,
            destination: .groupHeader(group: .resource(.browser), members: browserEntry.tabs, mergeTargets: mergeTargets)
        )
        let drag = IOSWorkspaceRoomTabDrag.begin(roomID: f.roomID, tab: .agent(f.devRoute.agentID))
        defer { IOSWorkspaceRoomTabDrag.active = nil }

        let plan = try #require(try drop.plan(drag, position: 22, height: 44).get())
        #expect(plan.groupsTabs)
        #expect(plan.edit == .group(.agent(f.devRoute.agentID), with: [f.preview.tabRef]))

        let updated = try strip.applyingOrThrowing(plan.edit, to: nil)
        let after = f.strip(layout: updated)
        #expect(after.entries.first(where: { $0.resourceKind == .browser })?.tabs == [f.doc.tabRef, f.admin.tabRef])
        let manual = try #require(after.entries.first(where: { !$0.isAutomaticGroup && $0.tabs.count == 2 }))
        #expect(manual.tabs == [f.preview.tabRef, .agent(f.devRoute.agentID)])
    }

    @Test("Whole-group drag moves an automatic Browser group before the Agent atomically")
    func wholeAutomaticGroupMove() throws {
        let f = Fixture()
        let strip = f.strip()
        let browserEntry = try #require(strip.entries.first(where: { $0.resourceKind == .browser }))
        let drop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: true,
            destination: .row(.agent(f.devRoute.agentID), group: nil, members: nil)
        )
        let drag = IOSWorkspaceRoomTabDrag.begin(
            roomID: f.roomID,
            tab: f.doc.tabRef,
            group: browserEntry.tabs,
            resourceKind: .browser
        )
        defer { IOSWorkspaceRoomTabDrag.active = nil }

        let plan = try #require(try drop.plan(drag, position: 4, height: 44).get())
        #expect(plan.insertion == .before)
        #expect(plan.edit == .moveGroup(browserEntry.tabs, before: .agent(f.devRoute.agentID), resourceKind: .browser))

        let updated = try strip.applyingOrThrowing(plan.edit, to: nil)
        let after = f.strip(layout: updated)
        #expect(after.entries.first?.resourceKind == .browser)
    }

    @Test("Dragging a single Agent below an automatic Browser header or to the end preserves the final rendered order", arguments: [false, true])
    func draggingSingleAgentPastAutomaticBrowserGroupPersistsOrder(toEnd: Bool) throws {
        let f = Fixture()
        let strip = f.strip()
        let browserEntry = try #require(strip.entries.first(where: { $0.resourceKind == .browser }))
        let destination: IOSWorkspaceRoomTabDrop.Destination = toEnd
            ? .end
            : .groupHeader(group: .resource(.browser), members: browserEntry.tabs, mergeTargets: [f.preview.tabRef])
        let drop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: true,
            destination: destination
        )
        let drag = IOSWorkspaceRoomTabDrag.begin(roomID: f.roomID, tab: .agent(f.devRoute.agentID))
        defer { IOSWorkspaceRoomTabDrag.active = nil }

        let plan = try #require(try drop.plan(drag, position: toEnd ? 10 : 40, height: 44).get())
        #expect(!plan.groupsTabs)
        let updated = try strip.applyingOrThrowing(plan.edit, to: nil)
        #expect(updated.ordersGroups == true)

        let after = f.strip(layout: updated)
        #expect(after.entries.map(\.id) == [.group(.resource(.files)), .group(.resource(.browser)), .tab(.agent(f.devRoute.agentID))])
    }

    @Test("First cross-Host drag with Browser preceding Files in raw catalog preserves untouched Files -> Browser order")
    func firstCrossHostDragWithNonCanonicalCatalogOrder() throws {
        let f = Fixture()
        // Raw resource array intentionally puts Browser (Host A/B) BEFORE Files (Host A).
        let nonCanonicalResources = [f.doc, f.preview, f.sharedFile]
        let strip = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: nonCanonicalResources, layout: nil)
        // Before drag, canonical visual order is Dev -> Files -> Browser.
        #expect(strip.entries.map(\.id) == [.tab(.agent(f.devRoute.agentID)), .group(.resource(.files)), .group(.resource(.browser))])

        let browserEntry = try #require(strip.entries.first(where: { $0.resourceKind == .browser }))
        let drop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: true,
            destination: .groupHeader(group: .resource(.browser), members: browserEntry.tabs, mergeTargets: [f.preview.tabRef])
        )
        let drag = IOSWorkspaceRoomTabDrag.begin(roomID: f.roomID, tab: .agent(f.devRoute.agentID))
        defer { IOSWorkspaceRoomTabDrag.active = nil }

        let plan = try #require(try drop.plan(drag, position: 40, height: 44).get())
        let updated = try strip.applyingOrThrowing(plan.edit, to: nil)
        let after = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: nonCanonicalResources, layout: updated)
        #expect(after.entries.map(\.id) == [.group(.resource(.files)), .group(.resource(.browser)), .tab(.agent(f.devRoute.agentID))])
    }

    @Test("Reordering inside an expanded Browser group after custom group ordering keeps Browser at the front")
    func intraGroupReorderAfterCustomGroupOrderKeepsCapsulePosition() throws {
        let f = Fixture()
        // Custom layout previously moved Browser(doc) to the front before Dev and Files.
        let savedLayout = WorkspaceRoomTabLayout(
            order: [f.doc.tabRef, .agent(f.devRoute.agentID), f.sharedFile.tabRef],
            ordersGroups: true
        )
        // A second webpage (preview) opens later and joins Browser: displayed order is Browser(doc, preview) -> Dev -> Files.
        let resources = [f.doc, f.sharedFile, f.preview]
        let strip = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: resources, layout: savedLayout)
        #expect(strip.entries.map(\.id) == [.group(.resource(.browser)), .tab(.agent(f.devRoute.agentID)), .group(.resource(.files))])
        let browserEntry = try #require(strip.entries.first(where: { $0.resourceKind == .browser }))
        #expect(browserEntry.tabs == [f.doc.tabRef, f.preview.tabRef])

        // Expand Browser and drag doc below preview -> Browser stays first with [preview, doc].
        let drop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: true,
            destination: .row(f.preview.tabRef, group: .resource(.browser), members: browserEntry.tabs)
        )
        let drag = IOSWorkspaceRoomTabDrag.begin(roomID: f.roomID, tab: f.doc.tabRef)
        defer { IOSWorkspaceRoomTabDrag.active = nil }

        let plan = try #require(try drop.plan(drag, position: 40, height: 44).get())
        let updated = try strip.applyingOrThrowing(plan.edit, to: savedLayout)
        let after = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: resources, layout: updated)
        #expect(after.entries.map(\.id) == [.group(.resource(.browser)), .tab(.agent(f.devRoute.agentID)), .group(.resource(.files))])
        #expect(after.entries.first?.tabs == [f.preview.tabRef, f.doc.tabRef])
    }

    @Test("Dropping a tab below a group header or using Move Later after custom group order does not skip subsequent groups")
    func crossGroupDropBelowHeaderAndMoveLaterRespectNextVisibleEntry() throws {
        let f = Fixture()
        // Custom layout ordered Dev -> Browser(doc) -> Files, then a new webpage `preview` arrived later:
        // underlying layout order becomes [dev, doc, sharedFile, preview] while visual strip is Dev -> Browser(doc, preview) -> Files.
        let savedLayout = WorkspaceRoomTabLayout(
            order: [.agent(f.devRoute.agentID), f.doc.tabRef, f.sharedFile.tabRef],
            ordersGroups: true
        )
        let resources = [f.doc, f.sharedFile, f.preview]
        let strip = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: resources, layout: savedLayout)
        #expect(strip.entries.map(\.id) == [.tab(.agent(f.devRoute.agentID)), .group(.resource(.browser)), .group(.resource(.files))])
        let browserEntry = try #require(strip.entries.first(where: { $0.resourceKind == .browser }))
        #expect(browserEntry.tabs == [f.doc.tabRef, f.preview.tabRef])

        // 1. Dragging Dev onto the bottom edge of Browser header must place Dev between Browser and Files (NOT after Files).
        let drop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: true,
            destination: .groupHeader(group: .resource(.browser), members: browserEntry.tabs, mergeTargets: [f.doc.tabRef])
        )
        let drag = IOSWorkspaceRoomTabDrag.begin(roomID: f.roomID, tab: .agent(f.devRoute.agentID))
        defer { IOSWorkspaceRoomTabDrag.active = nil }
        let plan = try #require(try drop.plan(drag, position: 40, height: 44).get())
        let afterDragLayout = try strip.applyingOrThrowing(plan.edit, to: savedLayout)
        let afterDragStrip = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: resources, layout: afterDragLayout)
        #expect(afterDragStrip.entries.map(\.id) == [.group(.resource(.browser)), .tab(.agent(f.devRoute.agentID)), .group(.resource(.files))])

        // 2. Move Later menu entry on Dev produces the exact same Browser -> Dev -> Files result.
        let menuEdit = try #require(
            IOSWorkspaceRoomTabDrop.crossGroupMoveAfterEdit(
                moving: .agent(f.devRoute.agentID),
                afterEntryContaining: f.doc.tabRef,
                in: strip
            )
        )
        let afterMenuLayout = try strip.applyingOrThrowing(menuEdit, to: savedLayout)
        let afterMenuStrip = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: resources, layout: afterMenuLayout)
        #expect(afterMenuStrip.entries.map(\.id) == [.group(.resource(.browser)), .tab(.agent(f.devRoute.agentID)), .group(.resource(.files))])

        // 3. Reordering inside Browser first (Browser(preview, doc)) and then moving Dev below Browser still gives Browser(preview, doc) -> Dev -> Files.
        let reorderedBrowser = try strip.applyingOrThrowing(.moveToEnd(f.doc.tabRef, after: f.preview.tabRef, groupMembership: .leave), to: savedLayout)
        let reorderedStrip = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: resources, layout: reorderedBrowser)
        let afterReorderMove = try #require(
            IOSWorkspaceRoomTabDrop.crossGroupMoveAfterEdit(
                moving: .agent(f.devRoute.agentID),
                afterEntryContaining: f.preview.tabRef,
                in: reorderedStrip
            )
        )
        let finalLayout = try reorderedStrip.applyingOrThrowing(afterReorderMove, to: reorderedBrowser)
        let finalStrip = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: resources, layout: finalLayout)
        #expect(finalStrip.entries.map(\.id) == [.group(.resource(.browser)), .tab(.agent(f.devRoute.agentID)), .group(.resource(.files))])
        #expect(finalStrip.entries.first?.tabs == [f.preview.tabRef, f.doc.tabRef])

        // 4. Dropping Dev on the bottom edge of Browser when Dev is ALREADY right after Browser is a clean no-op (nil).
        let noopDrop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: afterDragStrip,
            supportsTabLayout: true,
            destination: .groupHeader(group: .resource(.browser), members: [f.doc.tabRef, f.preview.tabRef], mergeTargets: [f.doc.tabRef])
        )
        #expect(try noopDrop.plan(drag, position: 40, height: 44).get() == nil)
    }

    @Test("Dragging the first member of a manual group onto the bottom edge of the preceding row leaves the manual group")
    func draggingFirstManualGroupMemberBelowPrecedingRowLeavesGroup() throws {
        let f = Fixture()
        let manualGroup = UUID()
        // Layout: Dev -> Manual(Preview, Repo) -> Browser(Docs, Admin)
        let savedLayout = WorkspaceRoomTabLayout(
            order: [.agent(f.devRoute.agentID), f.preview.tabRef, f.sharedFile.tabRef, f.doc.tabRef, f.admin.tabRef],
            groups: [f.preview.tabRef: manualGroup, f.sharedFile.tabRef: manualGroup]
        )
        let resources = [f.sharedFile, f.doc, f.admin, f.preview]
        let strip = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: resources, layout: savedLayout)
        #expect(strip.entries.map(\.id) == [.tab(.agent(f.devRoute.agentID)), .group(.manual(manualGroup)), .group(.resource(.browser))])

        let drop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: true,
            destination: .row(.agent(f.devRoute.agentID), group: nil, members: nil)
        )
        let drag = IOSWorkspaceRoomTabDrag.begin(roomID: f.roomID, tab: f.preview.tabRef)
        defer { IOSWorkspaceRoomTabDrag.active = nil }

        let plan = try #require(try drop.plan(drag, position: 40, height: 44).get())
        let updated = try strip.applyingOrThrowing(plan.edit, to: savedLayout)
        #expect(updated.groups.isEmpty)

        let after = WorkspaceRoomTabStrip(routes: [f.devRoute], resources: resources, layout: updated)
        #expect(after.entries.map(\.id) == [.tab(.agent(f.devRoute.agentID)), .group(.resource(.files)), .group(.resource(.browser))])
        #expect(after.entries.first(where: { $0.resourceKind == .browser })?.tabs.contains(f.preview.tabRef) == true)
        #expect(after.entries.first(where: { $0.resourceKind == .files })?.tabs == [f.sharedFile.tabRef])
    }

    @Test("Swapping two standalone Agents keeps ordersGroups unset so later Files still appear before Browser")
    func swappingAgentsPreservesDefaultAutomaticGroupOrderForFutureResources() throws {
        let f = Fixture()
        let reviewRoute = WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: f.hostB, paneID: UUID()),
            host: .remote(hostID: "pair-b"), pairID: "pair-b", hostID: f.hostB, hostDisplayName: "Mac B", title: "Review", isOnline: true
        )
        let initialResources = [f.doc]
        let initialStrip = WorkspaceRoomTabStrip(routes: [f.devRoute, reviewRoute], resources: initialResources, layout: nil)
        #expect(initialStrip.entries.map(\.id) == [.tab(.agent(f.devRoute.agentID)), .tab(.agent(reviewRoute.agentID)), .group(.resource(.browser))])

        // 1. Drag Dev to bottom edge of Review (and verify Move Later produces the same edit)
        let drop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: initialStrip,
            supportsTabLayout: true,
            destination: .row(.agent(reviewRoute.agentID), group: nil, members: nil)
        )
        let drag = IOSWorkspaceRoomTabDrag.begin(roomID: f.roomID, tab: .agent(f.devRoute.agentID))
        defer { IOSWorkspaceRoomTabDrag.active = nil }
        let plan = try #require(try drop.plan(drag, position: 40, height: 44).get())
        let menuEdit = try #require(
            IOSWorkspaceRoomTabDrop.crossGroupMoveAfterEdit(
                moving: .agent(f.devRoute.agentID),
                afterEntryContaining: .agent(reviewRoute.agentID),
                in: initialStrip
            )
        )
        #expect(plan.edit == menuEdit)

        let updated = try initialStrip.applyingOrThrowing(plan.edit, to: nil)
        #expect(updated.ordersGroups == nil)

        // 2. When a new Files resource arrives later, canonical order Review -> Dev -> Files -> Browser is preserved.
        let withNewFiles = WorkspaceRoomTabStrip(
            routes: [f.devRoute, reviewRoute],
            resources: [f.doc, f.sharedFile],
            layout: updated
        )
        #expect(withNewFiles.entries.map(\.id) == [
            .tab(.agent(reviewRoute.agentID)),
            .tab(.agent(f.devRoute.agentID)),
            .group(.resource(.files)),
            .group(.resource(.browser)),
        ])
    }

    @Test("Moving an Agent below a manual group in default group order places it between the manual group and Files while keeping ordersGroups nil")
    func movingAgentBelowManualGroupBeforeAutomaticFilesPreservesDefaultOrder() throws {
        let f = Fixture()
        let reviewRoute = WorkspaceRoomPaneRoute(
            agentID: AgentID(hostID: f.hostB, paneID: UUID()),
            host: .remote(hostID: "pair-b"), pairID: "pair-b", hostID: f.hostB, hostDisplayName: "Mac B", title: "Review", isOnline: true
        )
        let routes = [f.devRoute, reviewRoute]
        let resources = [f.sharedFile, f.preview]

        // 1. Default strip: Dev -> Review -> Files -> Browser(Preview). Merge Review with Browser(Preview).
        let initialStrip = WorkspaceRoomTabStrip(routes: routes, resources: resources, layout: nil)
        let mergedLayout = try initialStrip.applyingOrThrowing(.group(.agent(reviewRoute.agentID), with: [f.preview.tabRef]), to: nil)
        let manualGroupID = try #require(mergedLayout.groups[f.preview.tabRef])
        let mergedStrip = WorkspaceRoomTabStrip(routes: routes, resources: resources, layout: mergedLayout)
        #expect(mergedStrip.entries.map(\.id) == [
            .tab(.agent(f.devRoute.agentID)),
            .group(.manual(manualGroupID)),
            .group(.resource(.files)),
        ])

        // 2. Drag Dev onto bottom edge of manual group header (and verify Move Later produces the same edit).
        let drop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: mergedStrip,
            supportsTabLayout: true,
            destination: .groupHeader(
                group: .manual(manualGroupID),
                members: [f.preview.tabRef, .agent(reviewRoute.agentID)],
                mergeTargets: [f.preview.tabRef, .agent(reviewRoute.agentID)]
            )
        )
        let drag = IOSWorkspaceRoomTabDrag.begin(roomID: f.roomID, tab: .agent(f.devRoute.agentID))
        defer { IOSWorkspaceRoomTabDrag.active = nil }
        let plan = try #require(try drop.plan(drag, position: 40, height: 44).get())
        let menuEdit = try #require(
            IOSWorkspaceRoomTabDrop.crossGroupMoveAfterEdit(
                moving: .agent(f.devRoute.agentID),
                afterEntryContaining: f.preview.tabRef,
                in: mergedStrip
            )
        )
        #expect(plan.edit == menuEdit)

        let afterMoveLayout = try mergedStrip.applyingOrThrowing(plan.edit, to: mergedLayout)
        #expect(afterMoveLayout.ordersGroups == nil)
        let afterMoveStrip = WorkspaceRoomTabStrip(routes: routes, resources: resources, layout: afterMoveLayout)
        #expect(afterMoveStrip.entries.map(\.id) == [
            .group(.manual(manualGroupID)),
            .tab(.agent(f.devRoute.agentID)),
            .group(.resource(.files)),
        ])

        // 3. Adding another automatic resource (Browser Doc) later preserves canonical Files -> Browser order.
        let withNewBrowser = WorkspaceRoomTabStrip(
            routes: routes,
            resources: [f.doc, f.sharedFile, f.preview],
            layout: afterMoveLayout
        )
        #expect(withNewBrowser.entries.map(\.id) == [
            .group(.manual(manualGroupID)),
            .tab(.agent(f.devRoute.agentID)),
            .group(.resource(.files)),
            .group(.resource(.browser)),
        ])
    }

    @Test("Drag guards reject private tabs, outside tabs on expanded members, different Rooms, and unsupported services")
    func dragRejectionsAndMixedGroupSanitization() throws {
        let f = Fixture()
        let strip = f.strip(includePrivate: true)
        let filesEntry = try #require(strip.entries.first(where: { $0.resourceKind == .files }))
        let browserEntry = try #require(strip.entries.first(where: { $0.resourceKind == .browser }))

        // 1. Different Room rejected
        let crossRoomDrop = IOSWorkspaceRoomTabDrop(
            roomID: UUID(),
            strip: strip,
            supportsTabLayout: true,
            destination: .end
        )
        let devDrag = IOSWorkspaceRoomTabDrag.begin(roomID: f.roomID, tab: .agent(f.devRoute.agentID))
        defer { IOSWorkspaceRoomTabDrag.active = nil }
        #expect(crossRoomDrop.plan(devDrag, position: 10, height: 44) == .failure(.differentRoom))

        // 2. Unsupported service rejected
        let unsupportedDrop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: false,
            destination: .end
        )
        #expect(unsupportedDrop.plan(devDrag, position: 10, height: 44) == .failure(.unsupported))

        // 3. Outside tab dropped on expanded member row receives dropOnHeaderToGroup guidance
        let memberDrop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: true,
            destination: .row(f.doc.tabRef, group: .resource(.browser), members: browserEntry.tabs)
        )
        #expect(memberDrop.plan(devDrag, position: 22, height: 44) == .failure(.dropOnHeaderToGroup))

        // 4. Dragging a private tab is rejected
        let privateDrag = IOSWorkspaceRoomTabDrag.begin(roomID: f.roomID, tab: f.privateFile.tabRef)
        let endDrop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: true,
            destination: .end
        )
        #expect(endDrop.plan(privateDrag, position: 10, height: 44) == .failure(.privateTab))

        // 5. Moving a mixed Files group strips privateFile from the synced moveGroup edit
        let mixedGroupDrag = IOSWorkspaceRoomTabDrag.begin(
            roomID: f.roomID,
            tab: f.sharedFile.tabRef,
            group: filesEntry.tabs,
            resourceKind: .files
        )
        let beforeDevDrop = IOSWorkspaceRoomTabDrop(
            roomID: f.roomID,
            strip: strip,
            supportsTabLayout: true,
            destination: .row(.agent(f.devRoute.agentID), group: nil, members: nil)
        )
        let mixedPlan = try #require(try beforeDevDrop.plan(mixedGroupDrag, position: 4, height: 44).get())
        #expect(mixedPlan.edit == .moveGroup([f.sharedFile.tabRef], before: .agent(f.devRoute.agentID), resourceKind: .files))
    }

    @Test("IOSFileBrowserWorkspaceStore.adopt adopts HostFileTab for parent directory and selects downloaded file")
    func adoptBrowserDownloadPreservesSelectedFile() throws {
        let store = IOSFileBrowserWorkspaceStore()
        let sessionID = UUID(), roomID = UUID()
        let hostFile = HostFileTab(
            id: UUID(),
            sessionName: "main",
            initialDirectory: "/Users/dev/Downloads",
            resourceSessionID: sessionID,
            sourceRoomID: roomID
        )
        let adopted = store.adopt(hostFile, hostID: "pair-b", selectedFile: "/Users/dev/Downloads/report.pdf")
        #expect(adopted.id == hostFile.id)
        #expect(adopted.path == "/Users/dev/Downloads")
        #expect(adopted.selectedFile == "/Users/dev/Downloads/report.pdf")
        #expect(adopted.sourceRoomID == roomID)
        let workspace = try #require(store.workspace(hostID: "pair-b", sessionName: "main"))
        #expect(workspace.tabs.contains(where: { $0.id == hostFile.id && $0.selectedFile == "/Users/dev/Downloads/report.pdf" }))
    }
}

#if os(macOS)
    @testable import CtrlxCore
    import CtrlxNetworking
    import Foundation
    import Testing
    @testable import CtrlxServerCore

    @Suite("HostWorkspaceRoomStore local persistence, atomic promotion & notesHostID fixation")
    struct HostWorkspaceRoomStoreTests {
        private func tempFileURL() -> URL {
            FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-host-rooms-\(UUID().uuidString)")
                .appendingPathComponent("rooms.json")
        }

        @Test("Persists rooms locally, supports atomic promotion & immutable notesHostID, enforces atomic move revisions, and detaches on delete")
        func persistencePromotionNotesHostAndAtomicMoves() async throws {
            let fileURL = tempFileURL()
            defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
            let hostID = UUID()
            let remoteHostID = UUID()
            let paneID = UUID()
            let promotedSessionID = UUID()
            let store = HostWorkspaceRoomStore(fileURL: fileURL, hostID: hostID)

            // Atomic promotion with explicit id, notesHostID, description, pin, and initialMembers
            let promotedResp = try await store.handle(
                ManageWorkspaceRooms(
                    .create(
                        .init(
                            id: promotedSessionID,
                            name: "Core",
                            description: "Core workspace",
                            emoji: "⚙️",
                            color: "blue",
                            isPinned: true,
                            notesHostID: hostID,
                            initialMembers: [WorkspaceRoomInitialMember(hostID: remoteHostID, paneID: paneID)]
                        )
                    )
                )
            )
            #expect(promotedResp.error == nil)
            let roomA = try #require(promotedResp.room)
            #expect(roomA.id == promotedSessionID)
            #expect(roomA.notesHostID == hostID)
            #expect(roomA.description == "Core workspace")
            #expect(roomA.isPinned)
            #expect(roomA.members.count == 1)

            // Duplicate id promotion fails cleanly with .conflict
            let dupResp = try await store.handle(
                ManageWorkspaceRooms(.create(.init(id: promotedSessionID, name: "Duplicate")))
            )
            #expect(dupResp.error?.code == .conflict)

            // New Room starts with notesHostID == nil, fixes once on first write, then rejects reassignment
            let createdB = try await store.handle(ManageWorkspaceRooms(.create(.init(name: "App"))))
            let roomB = try #require(createdB.room)
            #expect(roomB.notesHostID == nil)

            let fixedNotesResp = try await store.handle(
                ManageWorkspaceRooms(.update(roomID: roomB.id, .init(notesHostID: remoteHostID, expectedRevision: roomB.revision)))
            )
            let roomBFixed = try #require(fixedNotesResp.room)
            #expect(roomBFixed.notesHostID == remoteHostID)

            let reassignNotesResp = try await store.handle(
                ManageWorkspaceRooms(.update(roomID: roomB.id, .init(notesHostID: hostID, expectedRevision: roomBFixed.revision)))
            )
            #expect(reassignNotesResp.error?.code == .conflict)

            // Reject move with stale source revision
            let staleMove = try await store.handle(
                ManageWorkspaceRooms(
                    .assignMember(
                        AssignWorkspaceRoomMemberRequest(
                            hostID: remoteHostID,
                            paneID: paneID,
                            targetRoomID: roomB.id,
                            expectedSourceRoomID: roomA.id,
                            hasExpectedSourceRoom: true,
                            expectedSourceRevision: 99,
                            expectedTargetRevision: roomBFixed.revision
                        )
                    )
                )
            )
            #expect(staleMove.error?.code == .conflict)

            // Atomic move with current revisions succeeds
            let moved = try await store.handle(
                ManageWorkspaceRooms(
                    .assignMember(
                        AssignWorkspaceRoomMemberRequest(
                            hostID: remoteHostID,
                            paneID: paneID,
                            targetRoomID: roomB.id,
                            expectedSourceRoomID: roomA.id,
                            hasExpectedSourceRoom: true,
                            expectedSourceRevision: roomA.revision,
                            expectedTargetRevision: roomBFixed.revision
                        )
                    )
                )
            )
            #expect(moved.error == nil)
            #expect(moved.snapshot.room(id: roomA.id)?.members.isEmpty == true)
            #expect(moved.snapshot.room(id: roomB.id)?.members.count == 1)

            // Reopen from disk retains full state including notesHostID, description, and pin
            let reopened = HostWorkspaceRoomStore(fileURL: fileURL, hostID: hostID)
            let listed = try await reopened.handle(ManageWorkspaceRooms(.list, expectedHostID: hostID))
            #expect(listed.error == nil)
            #expect(listed.snapshot.rooms.count == 2)
            #expect(listed.snapshot.room(id: roomA.id)?.notesHostID == hostID)
            #expect(listed.snapshot.room(id: roomA.id)?.isPinned == true)
            #expect(listed.snapshot.room(id: roomB.id)?.contains(agentID: AgentID(hostID: remoteHostID, paneID: paneID)) == true)

            // Mismatched expectedHostID is rejected
            let wrongHost = try await reopened.handle(ManageWorkspaceRooms(.list, expectedHostID: UUID()))
            #expect(wrongHost.error?.code == .conflict)

            // Delete detaches member cleanly
            let rBRev = try #require(listed.snapshot.room(id: roomB.id)?.revision)
            let deleted = try await reopened.handle(ManageWorkspaceRooms(.delete(roomID: roomB.id, expectedRevision: rBRev)))
            #expect(deleted.error == nil)
            #expect(deleted.snapshot.rooms.map(\.id) == [roomA.id])

            // Per-member allowReassign (#9): reject stealing allowReassign=false pane while permitting allowReassign=true dragged pane.
            let paneU1 = UUID()
            let paneU2 = UUID()
            let paneD = UUID()
            let roomP = try #require(try await reopened.handle(
                ManageWorkspaceRooms(.create(.init(name: "P", initialMembers: [.init(hostID: remoteHostID, paneID: paneD)])))
            ).room)
            let roomQ = try #require(try await reopened.handle(
                ManageWorkspaceRooms(.create(.init(name: "Q", initialMembers: [.init(hostID: hostID, paneID: paneU1)])))
            ).room)
            let conflictResp = try await reopened.handle(
                ManageWorkspaceRooms(.create(.init(
                    name: "Conflict",
                    initialMembers: [
                        .init(hostID: hostID, paneID: paneU1, allowReassign: false),
                        .init(hostID: remoteHostID, paneID: paneD, allowReassign: true),
                    ],
                    allowReassignExistingMembers: false
                )))
            )
            #expect(conflictResp.error?.code == .conflict)
            #expect(conflictResp.snapshot.room(id: roomQ.id)?.contains(hostID: hostID, paneID: paneU1) == true)
            #expect(conflictResp.snapshot.room(id: roomP.id)?.contains(hostID: remoteHostID, paneID: paneD) == true)

            let okResp = try await reopened.handle(
                ManageWorkspaceRooms(.create(.init(
                    name: "Promoted",
                    initialMembers: [
                        .init(hostID: hostID, paneID: paneU2, allowReassign: false),
                        .init(hostID: remoteHostID, paneID: paneD, allowReassign: true),
                    ],
                    allowReassignExistingMembers: false
                )))
            )
            #expect(okResp.error == nil)
            #expect(okResp.room?.contains(hostID: hostID, paneID: paneU2) == true)
            #expect(okResp.room?.contains(hostID: remoteHostID, paneID: paneD) == true)
            #expect(okResp.snapshot.room(id: roomQ.id)?.contains(hostID: hostID, paneID: paneU1) == true)
            #expect(okResp.snapshot.room(id: roomP.id)?.contains(hostID: remoteHostID, paneID: paneD) == false)
        }

        @Test("Persists tabLayout, advertises supportsTabLayout even after legacy disk load, and preserves tabLayout on metadata-only updates")
        func tabLayoutPersistenceLegacyLoadAndMetadataPreservation() async throws {
            let fileURL = tempFileURL()
            defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
            let hostID = UUID()
            let roomID = UUID()
            let agent = WorkspaceRoomTabID.agent(AgentID(hostID: hostID, paneID: UUID()))
            let browser = WorkspaceRoomTabID.resource(.init(hostID: hostID, sessionID: UUID(), kind: .browser, tabID: UUID()))
            let groupID = UUID()
            let layout = WorkspaceRoomTabLayout(order: [browser, agent], groups: [browser: groupID, agent: groupID], ordersGroups: true)

            // Seed legacy on-disk JSON without supportsTabLayout or tabLayout
            let legacy = """
            {"revision":1,"rooms":[{"id":"\(roomID.uuidString)","name":"Legacy","isPinned":false,"sortOrder":0,"revision":1,"createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z","members":[]}]}
            """
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(legacy.utf8).write(to: fileURL)

            let store = HostWorkspaceRoomStore(fileURL: fileURL, hostID: hostID)
            let listed = try await store.handle(ManageWorkspaceRooms(.list))
            #expect(listed.snapshot.supportsTabLayout == true)
            #expect(listed.snapshot.room(id: roomID)?.tabLayout == nil)

            // Update with tabLayout
            let updated = try await store.handle(
                ManageWorkspaceRooms(.update(roomID: roomID, .init(tabLayout: layout, expectedRevision: 1)))
            )
            #expect(updated.error == nil)
            #expect(updated.room?.tabLayout == layout)

            // Metadata-only update (older client omitting tabLayout) MUST preserve existing tabLayout
            let renamed = try await store.handle(
                ManageWorkspaceRooms(.update(roomID: roomID, .init(name: "Renamed", expectedRevision: 2)))
            )
            #expect(renamed.error == nil)
            #expect(renamed.room?.name == "Renamed")
            #expect(renamed.room?.tabLayout == layout)

            // Reopen from disk retains tabLayout and supportsTabLayout == true
            let reopened = HostWorkspaceRoomStore(fileURL: fileURL, hostID: hostID)
            let reloaded = try await reopened.handle(ManageWorkspaceRooms(.list))
            #expect(reloaded.snapshot.supportsTabLayout == true)
            #expect(reloaded.snapshot.room(id: roomID)?.tabLayout == layout)

            // Explicit clearTabLayout clears it cleanly
            let cleared = try await reopened.handle(
                ManageWorkspaceRooms(.update(roomID: roomID, .init(clearTabLayout: true, expectedRevision: 3)))
            )
            #expect(cleared.error == nil)
            #expect(cleared.room?.tabLayout == nil)
        }

        @Test("HostFileTabService preserves sourceRoomID on open and restoreIndependent")
        @MainActor
        func hostFileTabSourceRoomIDPreservation() throws {
            let service = HostFileTabService()
            let roomID = UUID()
            let session = ResourceRoom(id: UUID(), name: "main", directory: "/tmp")
            let roomTab = try service.open(session: session, directory: "/tmp", sourceRoomID: roomID)
            let folderTab = try service.open(session: session, directory: "/tmp")
            #expect(roomTab.sourceRoomID == roomID)
            #expect(folderTab.sourceRoomID == nil)

            let restored = HostFileTabService()
            restored.restoreIndependent([roomTab, folderTab], sessions: [session])
            #expect(restored.tabs.first(where: { $0.id == roomTab.id })?.sourceRoomID == roomID)
            #expect(restored.tabs.first(where: { $0.id == folderTab.id })?.sourceRoomID == nil)
        }
    }
#endif

#if os(macOS)
    import CtrlxNetworking
    import Foundation
    import Testing
    @testable import CtrlxServerFeature

    @Suite("HostWorkspaceProjectStore local persistence & atomic operations")
    struct HostWorkspaceProjectStoreTests {
        private func tempFileURL() -> URL {
            FileManager.default.temporaryDirectory
                .appendingPathComponent("ctrlx-host-projects-\(UUID().uuidString)")
                .appendingPathComponent("projects.json")
        }

        @Test("Persists projects locally, enforces atomic move revisions, and detaches on delete")
        func persistenceAndAtomicMoves() async throws {
            let fileURL = tempFileURL()
            defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
            let hostID = UUID()
            let store = HostWorkspaceProjectStore(fileURL: fileURL, hostID: hostID)

            let createdA = try await store.handle(ManageWorkspaceProjects(.create(.init(name: "Core", emoji: "⚙️", color: "blue"))))
            let projectA = try #require(createdA.project)
            let createdB = try await store.handle(ManageWorkspaceProjects(.create(.init(name: "App"))))
            let projectB = try #require(createdB.project)

            let remoteHostID = UUID()
            let paneID = UUID()
            let assigned = try await store.handle(
                ManageWorkspaceProjects(
                    .assignMember(
                        AssignWorkspaceProjectMemberRequest(
                            hostID: remoteHostID,
                            paneID: paneID,
                            targetProjectID: projectA.id,
                            expectedSourceProjectID: nil,
                            hasExpectedSourceProject: true,
                            expectedTargetRevision: projectA.revision
                        )
                    )
                )
            )
            #expect(assigned.error == nil)
            #expect(assigned.snapshot.project(id: projectA.id)?.members.count == 1)

            // Reject move with stale source revision
            let staleMove = try await store.handle(
                ManageWorkspaceProjects(
                    .assignMember(
                        AssignWorkspaceProjectMemberRequest(
                            hostID: remoteHostID,
                            paneID: paneID,
                            targetProjectID: projectB.id,
                            expectedSourceProjectID: projectA.id,
                            hasExpectedSourceProject: true,
                            expectedSourceRevision: 1,
                            expectedTargetRevision: projectB.revision
                        )
                    )
                )
            )
            #expect(staleMove.error?.code == .conflict)

            // Atomic move with current revisions succeeds
            let currentA = try #require(assigned.snapshot.project(id: projectA.id))
            let moved = try await store.handle(
                ManageWorkspaceProjects(
                    .assignMember(
                        AssignWorkspaceProjectMemberRequest(
                            hostID: remoteHostID,
                            paneID: paneID,
                            targetProjectID: projectB.id,
                            expectedSourceProjectID: projectA.id,
                            hasExpectedSourceProject: true,
                            expectedSourceRevision: currentA.revision,
                            expectedTargetRevision: projectB.revision
                        )
                    )
                )
            )
            #expect(moved.error == nil)
            #expect(moved.snapshot.project(id: projectA.id)?.members.isEmpty == true)
            #expect(moved.snapshot.project(id: projectB.id)?.members.count == 1)

            // Reopen from disk retains full state
            let reopened = HostWorkspaceProjectStore(fileURL: fileURL, hostID: hostID)
            let listed = try await reopened.handle(ManageWorkspaceProjects(.list, expectedHostID: hostID))
            #expect(listed.error == nil)
            #expect(listed.snapshot.projects.count == 2)
            #expect(listed.snapshot.project(id: projectB.id)?.contains(agentID: AgentID(hostID: remoteHostID, paneID: paneID)) == true)

            // Mismatched expectedHostID is rejected
            let wrongHost = try await reopened.handle(ManageWorkspaceProjects(.list, expectedHostID: UUID()))
            #expect(wrongHost.error?.code == .conflict)

            // Delete detaches member cleanly
            let pBRev = try #require(listed.snapshot.project(id: projectB.id)?.revision)
            let deleted = try await reopened.handle(ManageWorkspaceProjects(.delete(projectID: projectB.id, expectedRevision: pBRev)))
            #expect(deleted.error == nil)
            #expect(deleted.snapshot.projects.map(\.id) == [projectA.id])
        }
    }
#endif

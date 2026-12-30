import CtrlxNetworking
import Foundation

/// Host-local durable Project store used in self-hosted `open` Relay mode (where a
/// designated Primary Mac Host owns Projects and paired devices read/mutate them via
/// E2EE `ManageWorkspaceProjects`) and for standalone local Mac usage.
actor HostWorkspaceProjectStore {
    private let fileURL: URL
    let hostID: UUID
    private var snapshot: WorkspaceProjectsSnapshot
    private var hasLoaded = false

    init(fileURL: URL, hostID: UUID) {
        self.fileURL = fileURL
        self.hostID = hostID
        self.snapshot = WorkspaceProjectsSnapshot(accountID: nil, revision: 0, projects: [])
    }

    func currentRevision() throws -> Int {
        try ensureLoaded()
        return snapshot.revision
    }

    func currentSnapshot() throws -> WorkspaceProjectsSnapshot {
        try ensureLoaded()
        return snapshot
    }

    func handle(_ request: ManageWorkspaceProjects, now: Date = Date()) throws -> WorkspaceProjectsResponse {
        guard request.version == WorkspaceProjectWire.version else {
            return WorkspaceProjectsResponse(
                hostID: hostID,
                snapshot: (try? currentSnapshot()) ?? WorkspaceProjectsSnapshot(),
                error: WorkspaceProjectError(code: .unsupported, message: "Update CtrlX to manage Workspace Projects.")
            )
        }
        if let expectedHostID = request.expectedHostID, expectedHostID != hostID {
            return WorkspaceProjectsResponse(
                hostID: hostID,
                snapshot: (try? currentSnapshot()) ?? WorkspaceProjectsSnapshot(),
                error: WorkspaceProjectError(code: .conflict, message: "The Primary Project Host identity changed. Reload before retrying.")
            )
        }
        try ensureLoaded()
        do {
            switch request.operation {
            case .list:
                return WorkspaceProjectsResponse(hostID: hostID, snapshot: snapshot)
            case let .create(payload):
                return try create(payload, now: now)
            case let .update(projectID, payload):
                return try update(id: projectID, payload, now: now)
            case let .delete(projectID, expectedRevision):
                return try delete(id: projectID, expectedRevision: expectedRevision)
            case let .assignMember(payload):
                return try assignMember(payload, now: now)
            case let .reorder(payload):
                return try reorder(payload, now: now)
            }
        } catch let error as WorkspaceProjectError {
            return WorkspaceProjectsResponse(hostID: hostID, snapshot: snapshot, error: error)
        }
    }

    private func create(_ request: CreateWorkspaceProjectRequest, now: Date) throws -> WorkspaceProjectsResponse {
        let name = try WorkspaceProjectWire.validateName(request.name)
        let emoji = try WorkspaceProjectWire.validateOptionalEmoji(request.emoji)
        let color = try WorkspaceProjectWire.validateOptionalColor(request.color)
        guard snapshot.projects.count < WorkspaceProjectWire.maxProjectsPerAccount else {
            throw WorkspaceProjectError(
                code: .limitExceeded,
                message: "Reached the maximum of \(WorkspaceProjectWire.maxProjectsPerAccount) projects."
            )
        }
        let id = request.id ?? UUID()
        guard !snapshot.projects.contains(where: { $0.id == id }) else {
            throw WorkspaceProjectError(code: .conflict, message: "A project with this identifier already exists.")
        }
        let sortOrder = request.sortOrder ?? ((snapshot.projects.map(\.sortOrder).max() ?? -1) + 1)
        let created = WorkspaceProject(
            id: id,
            name: name,
            emoji: emoji,
            color: color,
            sortOrder: sortOrder,
            revision: 1,
            createdAt: now,
            updatedAt: now,
            members: []
        )
        var projects = snapshot.projects
        projects.append(created)
        projects.sort(by: Self.projectOrder)
        try persist(projects: projects)
        return WorkspaceProjectsResponse(hostID: hostID, snapshot: snapshot, project: snapshot.project(id: id))
    }

    private func update(id: UUID, _ request: UpdateWorkspaceProjectRequest, now: Date) throws -> WorkspaceProjectsResponse {
        let validatedName = try request.name.map(WorkspaceProjectWire.validateName)
        let validatedEmoji = try request.emoji.map { try WorkspaceProjectWire.validateOptionalEmoji($0) }
        let validatedColor = try request.color.map { try WorkspaceProjectWire.validateOptionalColor($0) }
        var projects = snapshot.projects
        guard let index = projects.firstIndex(where: { $0.id == id }) else {
            throw WorkspaceProjectError(code: .notFound, message: "This project no longer exists.")
        }
        guard projects[index].revision == request.expectedRevision else {
            throw WorkspaceProjectError(code: .conflict, message: "This project changed on another device. Reload and try again.")
        }
        if let validatedName {
            projects[index].name = validatedName
        }
        if request.clearEmoji == true {
            projects[index].emoji = nil
        } else if let validatedEmoji {
            projects[index].emoji = validatedEmoji
        }
        if request.clearColor == true {
            projects[index].color = nil
        } else if let validatedColor {
            projects[index].color = validatedColor
        }
        if let sortOrder = request.sortOrder {
            projects[index].sortOrder = sortOrder
        }
        projects[index].revision += 1
        projects[index].updatedAt = now
        projects.sort(by: Self.projectOrder)
        try persist(projects: projects)
        return WorkspaceProjectsResponse(hostID: hostID, snapshot: snapshot, project: snapshot.project(id: id))
    }

    private func delete(id: UUID, expectedRevision: Int?) throws -> WorkspaceProjectsResponse {
        var projects = snapshot.projects
        guard let index = projects.firstIndex(where: { $0.id == id }) else {
            throw WorkspaceProjectError(code: .notFound, message: "This project no longer exists.")
        }
        if let expectedRevision, projects[index].revision != expectedRevision {
            throw WorkspaceProjectError(code: .conflict, message: "This project changed on another device. Reload and try again.")
        }
        // Detaches members without affecting any underlying Agent process.
        projects.remove(at: index)
        try persist(projects: projects)
        return WorkspaceProjectsResponse(hostID: hostID, snapshot: snapshot)
    }

    private func assignMember(_ request: AssignWorkspaceProjectMemberRequest, now: Date) throws -> WorkspaceProjectsResponse {
        var projects = snapshot.projects
        let agentID = AgentID(hostID: request.hostID, paneID: request.paneID)
        let sourceIndex = projects.firstIndex { $0.contains(agentID: agentID) }
        let currentSourceID = sourceIndex.map { projects[$0].id }

        if request.hasExpectedSourceProject {
            guard currentSourceID == request.expectedSourceProjectID else {
                throw WorkspaceProjectError(
                    code: .conflict,
                    message: "This Agent's project assignment changed on another device. Reload and try again."
                )
            }
        }
        if let sourceIndex, let expectedSourceRevision = request.expectedSourceRevision {
            guard projects[sourceIndex].revision == expectedSourceRevision else {
                throw WorkspaceProjectError(
                    code: .conflict,
                    message: "The source project changed on another device. Reload and try again."
                )
            }
        }

        if let targetID = request.targetProjectID {
            guard let targetIndex = projects.firstIndex(where: { $0.id == targetID }) else {
                throw WorkspaceProjectError(code: .notFound, message: "The destination project no longer exists.")
            }
            if let expectedTargetRevision = request.expectedTargetRevision {
                guard projects[targetIndex].revision == expectedTargetRevision else {
                    throw WorkspaceProjectError(
                        code: .conflict,
                        message: "The destination project changed on another device. Reload and try again."
                    )
                }
            }
            if sourceIndex != targetIndex {
                guard projects[targetIndex].members.count < WorkspaceProjectWire.maxMembersPerProject else {
                    throw WorkspaceProjectError(
                        code: .limitExceeded,
                        message: "This project has reached the maximum of \(WorkspaceProjectWire.maxMembersPerProject) Agents."
                    )
                }
                if sourceIndex == nil {
                    let totalMembers = projects.reduce(0) { $0 + $1.members.count }
                    guard totalMembers < WorkspaceProjectWire.maxTotalMembersPerAccount else {
                        throw WorkspaceProjectError(
                            code: .limitExceeded,
                            message: "Reached the maximum of \(WorkspaceProjectWire.maxTotalMembersPerAccount) assigned project Agents."
                        )
                    }
                }
            }

            let existingOrder = sourceIndex.flatMap { idx in
                projects[idx].members.first(where: { $0.agentID == agentID })?.sortOrder
            }
            if let sourceIndex, sourceIndex != targetIndex {
                projects[sourceIndex].members.removeAll { $0.agentID == agentID }
                projects[sourceIndex].revision += 1
                projects[sourceIndex].updatedAt = now
            }
            let nextOrder = request.sortOrder
                ?? (sourceIndex == targetIndex ? existingOrder : nil)
                ?? ((projects[targetIndex].members.map(\.sortOrder).max() ?? -1) + 1)
            projects[targetIndex].members.removeAll { $0.agentID == agentID }
            projects[targetIndex].members.append(
                WorkspaceProjectMember(
                    hostID: request.hostID,
                    paneID: request.paneID,
                    sortOrder: nextOrder,
                    addedAt: now
                )
            )
            projects[targetIndex].members.sort(by: Self.memberOrder)
            projects[targetIndex].revision += 1
            projects[targetIndex].updatedAt = now
        } else {
            guard let sourceIndex else {
                return WorkspaceProjectsResponse(hostID: hostID, snapshot: snapshot)
            }
            projects[sourceIndex].members.removeAll { $0.agentID == agentID }
            projects[sourceIndex].revision += 1
            projects[sourceIndex].updatedAt = now
        }

        try persist(projects: projects)
        return WorkspaceProjectsResponse(
            hostID: hostID,
            snapshot: snapshot,
            project: request.targetProjectID.flatMap { snapshot.project(id: $0) }
        )
    }

    private func reorder(_ request: ReorderWorkspaceProjectsRequest, now: Date) throws -> WorkspaceProjectsResponse {
        if let expectedRevision = request.expectedSnapshotRevision, snapshot.revision != expectedRevision {
            throw WorkspaceProjectError(code: .conflict, message: "Projects changed on another device. Reload and try again.")
        }
        var projects = snapshot.projects
        let byID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        var seen: Set<UUID> = []
        var ordered: [WorkspaceProject] = []
        for id in request.orderedProjectIDs where seen.insert(id).inserted {
            if let project = byID[id] {
                ordered.append(project)
            }
        }
        for project in projects where seen.insert(project.id).inserted {
            ordered.append(project)
        }
        for index in ordered.indices {
            ordered[index].sortOrder = index
            ordered[index].revision += 1
            ordered[index].updatedAt = now
        }
        projects = ordered
        try persist(projects: projects)
        return WorkspaceProjectsResponse(hostID: hostID, snapshot: snapshot)
    }

    private func ensureLoaded() throws {
        guard !hasLoaded else { return }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            snapshot = try decoder.decode(WorkspaceProjectsSnapshot.self, from: data)
        }
        hasLoaded = true
    }

    private func persist(projects: [WorkspaceProject]) throws {
        let next = WorkspaceProjectsSnapshot(
            accountID: nil,
            revision: snapshot.revision + 1,
            projects: projects
        )
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(next)
        try data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        snapshot = next
        hasLoaded = true
    }

    private static func projectOrder(_ lhs: WorkspaceProject, _ rhs: WorkspaceProject) -> Bool {
        if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func memberOrder(_ lhs: WorkspaceProjectMember, _ rhs: WorkspaceProjectMember) -> Bool {
        if lhs.sortOrder != rhs.sortOrder { return lhs.sortOrder < rhs.sortOrder }
        if lhs.addedAt != rhs.addedAt { return lhs.addedAt < rhs.addedAt }
        if lhs.hostID != rhs.hostID { return lhs.hostID.uuidString < rhs.hostID.uuidString }
        return lhs.paneID.uuidString < rhs.paneID.uuidString
    }
}

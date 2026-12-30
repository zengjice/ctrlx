import CtrlxNetworking
import Foundation

extension RelayAccessService {
    func listProjects(for principal: RelayPrincipal) async throws -> WorkspaceProjectsSnapshot {
        try await perform { db in
            try db.requireEnabled(principal.accountID)
            return try db.projectsSnapshot(accountID: principal.accountID)
        }
    }

    func createProject(
        _ request: CreateWorkspaceProjectRequest,
        for principal: RelayPrincipal,
        now: Date = Date()
    ) async throws -> WorkspaceProjectsResponse {
        let name = try WorkspaceProjectWire.validateName(request.name)
        let emoji = try WorkspaceProjectWire.validateOptionalEmoji(request.emoji)
        let color = try WorkspaceProjectWire.validateOptionalColor(request.color)
        return try await perform { db in
            try db.requireEnabled(principal.accountID)
            let existingCount = Int(
                try db.query(
                    "SELECT COUNT(*) AS c FROM projects WHERE account_id=?",
                    [.text(principal.accountID)]
                ).first?["c"] ?? "0"
            ) ?? 0
            guard existingCount < WorkspaceProjectWire.maxProjectsPerAccount else {
                throw WorkspaceProjectError(
                    code: .limitExceeded,
                    message: "This account has reached the maximum of \(WorkspaceProjectWire.maxProjectsPerAccount) projects."
                )
            }
            let id = request.id ?? UUID()
            let idText = id.uuidString
            if try !db.query("SELECT id FROM projects WHERE id=?", [.text(idText)]).isEmpty {
                throw WorkspaceProjectError(code: .conflict, message: "A project with this identifier already exists.")
            }
            let sortOrder: Int
            if let requestedOrder = request.sortOrder {
                sortOrder = requestedOrder
            } else {
                let maxOrder = Int(
                    try db.query(
                        "SELECT COALESCE(MAX(sort_order),-1) AS m FROM projects WHERE account_id=?",
                        [.text(principal.accountID)]
                    ).first?["m"] ?? "-1"
                ) ?? -1
                sortOrder = maxOrder + 1
            }
            let ts = Int64(now.timeIntervalSince1970)
            try db.query(
                """
                INSERT INTO projects(id,account_id,name,emoji,color,sort_order,revision,created_at,updated_at)
                VALUES(?,?,?,?,?,?,1,?,?)
                """,
                [
                    .text(idText),
                    .text(principal.accountID),
                    .text(name),
                    emoji.map(RelaySQLite.Value.text) ?? .null,
                    color.map(RelaySQLite.Value.text) ?? .null,
                    .integer(Int64(sortOrder)),
                    .integer(ts),
                    .integer(ts),
                ]
            )
            try db.bumpAccountProjectsRevision(accountID: principal.accountID)
            let snapshot = try db.projectsSnapshot(accountID: principal.accountID)
            return WorkspaceProjectsResponse(
                snapshot: snapshot,
                project: snapshot.project(id: id)
            )
        }
    }

    func updateProject(
        id: UUID,
        _ request: UpdateWorkspaceProjectRequest,
        for principal: RelayPrincipal,
        now: Date = Date()
    ) async throws -> WorkspaceProjectsResponse {
        let validatedName = try request.name.map(WorkspaceProjectWire.validateName)
        let validatedEmoji = try request.emoji.map { try WorkspaceProjectWire.validateOptionalEmoji($0) }
        let validatedColor = try request.color.map { try WorkspaceProjectWire.validateOptionalColor($0) }
        return try await perform { db in
            try db.requireEnabled(principal.accountID)
            guard let row = try db.query(
                "SELECT * FROM projects WHERE id=? AND account_id=?",
                [.text(id.uuidString), .text(principal.accountID)]
            ).first else {
                throw WorkspaceProjectError(code: .notFound, message: "This project no longer exists.")
            }
            let currentRevision = Int(row["revision"] ?? "0") ?? 0
            guard currentRevision == request.expectedRevision else {
                throw WorkspaceProjectError(code: .conflict, message: "This project changed on another device. Reload and try again.")
            }
            let nextName = validatedName ?? row["name"] ?? ""
            let nextEmoji: String? = if request.clearEmoji == true {
                nil
            } else if let validatedEmoji {
                validatedEmoji
            } else {
                row["emoji"]
            }
            let nextColor: String? = if request.clearColor == true {
                nil
            } else if let validatedColor {
                validatedColor
            } else {
                row["color"]
            }
            let nextOrder = request.sortOrder ?? (Int(row["sort_order"] ?? "0") ?? 0)
            let ts = Int64(now.timeIntervalSince1970)
            try db.query(
                """
                UPDATE projects
                SET name=?,emoji=?,color=?,sort_order=?,revision=revision+1,updated_at=?
                WHERE id=? AND account_id=? AND revision=?
                """,
                [
                    .text(nextName),
                    nextEmoji.map(RelaySQLite.Value.text) ?? .null,
                    nextColor.map(RelaySQLite.Value.text) ?? .null,
                    .integer(Int64(nextOrder)),
                    .integer(ts),
                    .text(id.uuidString),
                    .text(principal.accountID),
                    .integer(Int64(request.expectedRevision)),
                ]
            )
            try db.bumpAccountProjectsRevision(accountID: principal.accountID)
            let snapshot = try db.projectsSnapshot(accountID: principal.accountID)
            return WorkspaceProjectsResponse(
                snapshot: snapshot,
                project: snapshot.project(id: id)
            )
        }
    }

    func deleteProject(
        id: UUID,
        expectedRevision: Int?,
        for principal: RelayPrincipal
    ) async throws -> WorkspaceProjectsResponse {
        try await perform { db in
            try db.requireEnabled(principal.accountID)
            guard let row = try db.query(
                "SELECT revision FROM projects WHERE id=? AND account_id=?",
                [.text(id.uuidString), .text(principal.accountID)]
            ).first else {
                throw WorkspaceProjectError(code: .notFound, message: "This project no longer exists.")
            }
            if let expectedRevision {
                let currentRevision = Int(row["revision"] ?? "0") ?? 0
                guard currentRevision == expectedRevision else {
                    throw WorkspaceProjectError(code: .conflict, message: "This project changed on another device. Reload and try again.")
                }
            }
            // ON DELETE CASCADE detaches rows in `project_members` without affecting any Agent process.
            try db.query(
                "DELETE FROM projects WHERE id=? AND account_id=?",
                [.text(id.uuidString), .text(principal.accountID)]
            )
            try db.bumpAccountProjectsRevision(accountID: principal.accountID)
            let snapshot = try db.projectsSnapshot(accountID: principal.accountID)
            return WorkspaceProjectsResponse(snapshot: snapshot)
        }
    }

    /// Single-transaction member assignment / move / unassignment with source, target, and revision verification.
    func assignProjectMember(
        _ request: AssignWorkspaceProjectMemberRequest,
        for principal: RelayPrincipal,
        now: Date = Date()
    ) async throws -> WorkspaceProjectsResponse {
        try await perform { db in
            try db.requireEnabled(principal.accountID)
            let accountID = principal.accountID
            let hostText = request.hostID.uuidString
            let paneText = request.paneID.uuidString

            let existingRow = try db.query(
                "SELECT project_id,sort_order FROM project_members WHERE account_id=? AND host_id=? AND pane_id=?",
                [.text(accountID), .text(hostText), .text(paneText)]
            ).first
            let currentSourceID = existingRow?["project_id"].flatMap(UUID.init(uuidString:))

            if request.hasExpectedSourceProject {
                guard currentSourceID == request.expectedSourceProjectID else {
                    throw WorkspaceProjectError(
                        code: .conflict,
                        message: "This Agent's project assignment changed on another device. Reload and try again."
                    )
                }
            }
            if let currentSourceID, let expectedSourceRevision = request.expectedSourceRevision {
                let currentRevision = try db.projectRevision(id: currentSourceID, accountID: accountID)
                guard currentRevision == expectedSourceRevision else {
                    throw WorkspaceProjectError(
                        code: .conflict,
                        message: "The source project changed on another device. Reload and try again."
                    )
                }
            }

            let ts = Int64(now.timeIntervalSince1970)
            if let targetID = request.targetProjectID {
                guard let targetRevision = try db.projectRevision(id: targetID, accountID: accountID) else {
                    throw WorkspaceProjectError(code: .notFound, message: "The destination project no longer exists.")
                }
                if let expectedTargetRevision = request.expectedTargetRevision {
                    guard targetRevision == expectedTargetRevision else {
                        throw WorkspaceProjectError(
                            code: .conflict,
                            message: "The destination project changed on another device. Reload and try again."
                        )
                    }
                }
                if currentSourceID != targetID {
                    let targetMemberCount = Int(
                        try db.query(
                            "SELECT COUNT(*) AS c FROM project_members WHERE account_id=? AND project_id=?",
                            [.text(accountID), .text(targetID.uuidString)]
                        ).first?["c"] ?? "0"
                    ) ?? 0
                    guard targetMemberCount < WorkspaceProjectWire.maxMembersPerProject else {
                        throw WorkspaceProjectError(
                            code: .limitExceeded,
                            message: "This project has reached the maximum of \(WorkspaceProjectWire.maxMembersPerProject) Agents."
                        )
                    }
                    if currentSourceID == nil {
                        let totalMemberCount = Int(
                            try db.query(
                                "SELECT COUNT(*) AS c FROM project_members WHERE account_id=?",
                                [.text(accountID)]
                            ).first?["c"] ?? "0"
                        ) ?? 0
                        guard totalMemberCount < WorkspaceProjectWire.maxTotalMembersPerAccount else {
                            throw WorkspaceProjectError(
                                code: .limitExceeded,
                                message: "This account has reached the maximum of \(WorkspaceProjectWire.maxTotalMembersPerAccount) assigned project Agents."
                            )
                        }
                    }
                }

                let nextSortOrder: Int
                if let requestedOrder = request.sortOrder {
                    nextSortOrder = requestedOrder
                } else if currentSourceID == targetID, let existingOrder = existingRow?["sort_order"].flatMap(Int.init) {
                    nextSortOrder = existingOrder
                } else {
                    let maxOrder = Int(
                        try db.query(
                            "SELECT COALESCE(MAX(sort_order),-1) AS m FROM project_members WHERE account_id=? AND project_id=?",
                            [.text(accountID), .text(targetID.uuidString)]
                        ).first?["m"] ?? "-1"
                    ) ?? -1
                    nextSortOrder = maxOrder + 1
                }

                try db.query(
                    """
                    INSERT INTO project_members(account_id,project_id,host_id,pane_id,sort_order,added_at)
                    VALUES(?,?,?,?,?,?)
                    ON CONFLICT(account_id,host_id,pane_id) DO UPDATE SET
                        project_id=excluded.project_id,
                        sort_order=excluded.sort_order,
                        added_at=excluded.added_at
                    """,
                    [
                        .text(accountID),
                        .text(targetID.uuidString),
                        .text(hostText),
                        .text(paneText),
                        .integer(Int64(nextSortOrder)),
                        .integer(ts),
                    ]
                )
                if let currentSourceID, currentSourceID != targetID {
                    try db.bumpProjectRevision(id: currentSourceID, accountID: accountID, updatedAt: ts)
                }
                try db.bumpProjectRevision(id: targetID, accountID: accountID, updatedAt: ts)
            } else {
                guard let currentSourceID else {
                    let snapshot = try db.projectsSnapshot(accountID: accountID)
                    return WorkspaceProjectsResponse(snapshot: snapshot)
                }
                try db.query(
                    "DELETE FROM project_members WHERE account_id=? AND host_id=? AND pane_id=?",
                    [.text(accountID), .text(hostText), .text(paneText)]
                )
                try db.bumpProjectRevision(id: currentSourceID, accountID: accountID, updatedAt: ts)
            }

            try db.bumpAccountProjectsRevision(accountID: accountID)
            let snapshot = try db.projectsSnapshot(accountID: accountID)
            return WorkspaceProjectsResponse(
                snapshot: snapshot,
                project: request.targetProjectID.flatMap { snapshot.project(id: $0) }
            )
        }
    }

    func reorderProjects(
        _ request: ReorderWorkspaceProjectsRequest,
        for principal: RelayPrincipal,
        now: Date = Date()
    ) async throws -> WorkspaceProjectsResponse {
        try await perform { db in
            try db.requireEnabled(principal.accountID)
            let accountID = principal.accountID
            if let expectedRevision = request.expectedSnapshotRevision {
                let currentRevision = try db.accountProjectsRevision(accountID: accountID)
                guard currentRevision == expectedRevision else {
                    throw WorkspaceProjectError(code: .conflict, message: "Projects changed on another device. Reload and try again.")
                }
            }
            let existingRows = try db.query(
                "SELECT id FROM projects WHERE account_id=? ORDER BY sort_order ASC, created_at ASC",
                [.text(accountID)]
            )
            let existingIDs = existingRows.compactMap { $0["id"].flatMap(UUID.init(uuidString:)) }
            let existingSet = Set(existingIDs)
            var seen: Set<UUID> = []
            var ordered: [UUID] = []
            for id in request.orderedProjectIDs where existingSet.contains(id) && seen.insert(id).inserted {
                ordered.append(id)
            }
            for id in existingIDs where seen.insert(id).inserted {
                ordered.append(id)
            }
            let ts = Int64(now.timeIntervalSince1970)
            for (index, id) in ordered.enumerated() {
                try db.query(
                    "UPDATE projects SET sort_order=?,revision=revision+1,updated_at=? WHERE id=? AND account_id=?",
                    [.integer(Int64(index)), .integer(ts), .text(id.uuidString), .text(accountID)]
                )
            }
            try db.bumpAccountProjectsRevision(accountID: accountID)
            let snapshot = try db.projectsSnapshot(accountID: accountID)
            return WorkspaceProjectsResponse(snapshot: snapshot)
        }
    }
}

private extension RelaySQLite {
    func accountProjectsRevision(accountID: String) throws -> Int {
        Int(
            try query(
                "SELECT revision FROM account_project_meta WHERE account_id=?",
                [.text(accountID)]
            ).first?["revision"] ?? "0"
        ) ?? 0
    }

    func bumpAccountProjectsRevision(accountID: String) throws {
        try query(
            """
            INSERT INTO account_project_meta(account_id,revision) VALUES(?,1)
            ON CONFLICT(account_id) DO UPDATE SET revision=revision+1
            """,
            [.text(accountID)]
        )
    }

    func projectRevision(id: UUID, accountID: String) throws -> Int? {
        guard let row = try query(
            "SELECT revision FROM projects WHERE id=? AND account_id=?",
            [.text(id.uuidString), .text(accountID)]
        ).first else {
            return nil
        }
        return Int(row["revision"] ?? "0") ?? 0
    }

    func bumpProjectRevision(id: UUID, accountID: String, updatedAt: Int64) throws {
        try query(
            "UPDATE projects SET revision=revision+1,updated_at=? WHERE id=? AND account_id=?",
            [.integer(updatedAt), .text(id.uuidString), .text(accountID)]
        )
    }

    func projectsSnapshot(accountID: String) throws -> WorkspaceProjectsSnapshot {
        let revision = try accountProjectsRevision(accountID: accountID)
        let projectRows = try query(
            """
            SELECT id,name,emoji,color,sort_order,revision,created_at,updated_at
            FROM projects
            WHERE account_id=?
            ORDER BY sort_order ASC, created_at ASC, id ASC
            """,
            [.text(accountID)]
        )
        let memberRows = try query(
            """
            SELECT project_id,host_id,pane_id,sort_order,added_at
            FROM project_members
            WHERE account_id=?
            ORDER BY sort_order ASC, added_at ASC, host_id ASC, pane_id ASC
            """,
            [.text(accountID)]
        )
        var membersByProject: [UUID: [WorkspaceProjectMember]] = [:]
        for row in memberRows {
            guard
                let projectID = row["project_id"].flatMap(UUID.init(uuidString:)),
                let hostID = row["host_id"].flatMap(UUID.init(uuidString:)),
                let paneID = row["pane_id"].flatMap(UUID.init(uuidString:)) else {
                continue
            }
            let member = WorkspaceProjectMember(
                hostID: hostID,
                paneID: paneID,
                sortOrder: Int(row["sort_order"] ?? "0") ?? 0,
                addedAt: Date(timeIntervalSince1970: TimeInterval(Int64(row["added_at"] ?? "0") ?? 0))
            )
            membersByProject[projectID, default: []].append(member)
        }
        let projects = projectRows.compactMap { row -> WorkspaceProject? in
            guard let id = row["id"].flatMap(UUID.init(uuidString:)), let name = row["name"] else {
                return nil
            }
            return WorkspaceProject(
                id: id,
                name: name,
                emoji: row["emoji"],
                color: row["color"],
                sortOrder: Int(row["sort_order"] ?? "0") ?? 0,
                revision: Int(row["revision"] ?? "1") ?? 1,
                createdAt: Date(timeIntervalSince1970: TimeInterval(Int64(row["created_at"] ?? "0") ?? 0)),
                updatedAt: Date(timeIntervalSince1970: TimeInterval(Int64(row["updated_at"] ?? "0") ?? 0)),
                members: membersByProject[id] ?? []
            )
        }
        return WorkspaceProjectsSnapshot(
            accountID: accountID,
            revision: revision,
            projects: projects
        )
    }
}

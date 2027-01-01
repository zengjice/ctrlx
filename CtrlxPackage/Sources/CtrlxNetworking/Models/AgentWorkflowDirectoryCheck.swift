import Crypto
import Foundation

/// Pure lexical normalization for workflow working directory comparison.
/// Viewers must pass the target Host's home directory rather than their own.
public enum AgentWorkflowDirectoryPath {
    public static func normalize(_ rawPath: String, homeDirectory: String? = nil) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let expanded: String
        if let home = homeDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !home.isEmpty {
            let cleanHome = stripTrailingSlash(home)
            if trimmed == "~" {
                expanded = cleanHome
            } else if trimmed.hasPrefix("~/") {
                expanded = (cleanHome == "/" ? "" : cleanHome) + String(trimmed.dropFirst())
            } else {
                expanded = trimmed
            }
        } else {
            expanded = trimmed
        }

        if expanded.hasPrefix("/") {
            var standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
            standardized = stripTrailingSlash(standardized)
            return normalizeMacOSSystemPrefix(standardized)
        }

        var collapsed = expanded
        while collapsed.contains("//") {
            collapsed = collapsed.replacingOccurrences(of: "//", with: "/")
        }
        return stripTrailingSlash(collapsed)
    }

    public static func boundedForDisplay(_ path: String, maxUTF8Bytes: Int = 512) -> String {
        guard maxUTF8Bytes >= 16, path.utf8.count > maxUTF8Bytes else { return path }
        let ellipsis = "…"
        let budget = maxUTF8Bytes - ellipsis.utf8.count
        let headBudget = budget / 3
        let tailBudget = budget - headBudget

        var headBytes = 0
        var headScalars: [Unicode.Scalar] = []
        for scalar in path.unicodeScalars {
            let next = headBytes + scalar.utf8.count
            guard next <= headBudget else { break }
            headBytes = next
            headScalars.append(scalar)
        }

        var tailBytes = 0
        var tailScalars: [Unicode.Scalar] = []
        for scalar in path.unicodeScalars.reversed() {
            let next = tailBytes + scalar.utf8.count
            guard next <= tailBudget else { break }
            tailBytes = next
            tailScalars.append(scalar)
        }
        tailScalars.reverse()

        let head = String(String.UnicodeScalarView(headScalars))
        let tail = String(String.UnicodeScalarView(tailScalars))
        return "\(head)\(ellipsis)\(tail)"
    }

    private static func stripTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1, result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func normalizeMacOSSystemPrefix(_ path: String) -> String {
        for (alias, canonical) in [
            ("/private/tmp", "/tmp"),
            ("/private/var", "/var"),
            ("/private/etc", "/etc"),
        ] {
            if path == alias {
                return canonical
            }
            if path.hasPrefix(alias + "/") {
                return canonical + String(path.dropFirst(alias.count))
            }
        }
        return path
    }
}

/// Shared cross-role and target-directory consistency evaluation used by
/// Mac Host, Mac/iOS Viewers, CLI, and Orbie.
public struct AgentWorkflowDirectoryCheck: Codable, Equatable, Sendable {
    public enum RoleSource: String, Codable, Equatable, Sendable {
        case boundAgent
        case autoCreateExplicit
        case autoCreateWorkflowTarget
        case autoCreateFollowBoundRole
        case autoCreateExistingRoom
        case autoCreateForkSource
        case unresolved
    }

    public struct RoleDirectory: Codable, Equatable, Identifiable, Sendable {
        public let roleID: UUID
        public let roleName: String
        public let source: RoleSource
        public let rawDirectory: String?
        public let normalizedDirectory: String?
        public let differsFromTarget: Bool
        public let differsFromPeers: Bool
        public let hostID: UUID?

        public var id: UUID {
            roleID
        }

        public init(
            roleID: UUID,
            roleName: String,
            source: RoleSource,
            rawDirectory: String?,
            normalizedDirectory: String?,
            differsFromTarget: Bool,
            differsFromPeers: Bool,
            hostID: UUID? = nil
        ) {
            self.roleID = roleID
            self.roleName = roleName
            self.source = source
            self.rawDirectory = rawDirectory
            self.normalizedDirectory = normalizedDirectory
            self.differsFromTarget = differsFromTarget
            self.differsFromPeers = differsFromPeers
            self.hostID = hostID
        }
    }

    public let targetDirectory: String?
    public let normalizedTargetDirectory: String?
    public let roles: [RoleDirectory]
    public let distinctDirectories: [String]
    public let isStrictScenario: Bool
    public let deviatesFromTargetDirectory: Bool
    public let hasCrossRoleMismatch: Bool
    public let hasUnresolvedRoles: Bool
    /// SHA-256 hex digest binding definition revision, active role bindings and
    /// normalized directories so UI confirmations cannot survive a later directory change.
    public let fingerprint: String

    public init(
        targetDirectory: String?,
        normalizedTargetDirectory: String?,
        roles: [RoleDirectory],
        distinctDirectories: [String],
        isStrictScenario: Bool,
        deviatesFromTargetDirectory: Bool,
        hasCrossRoleMismatch: Bool,
        hasUnresolvedRoles: Bool,
        fingerprint: String
    ) {
        self.targetDirectory = targetDirectory
        self.normalizedTargetDirectory = normalizedTargetDirectory
        self.roles = roles
        self.distinctDirectories = distinctDirectories
        self.isStrictScenario = isStrictScenario
        self.deviatesFromTargetDirectory = deviatesFromTargetDirectory
        self.hasCrossRoleMismatch = hasCrossRoleMismatch
        self.hasUnresolvedRoles = hasUnresolvedRoles
        self.fingerprint = fingerprint
    }

    public var hasWarning: Bool {
        deviatesFromTargetDirectory || hasCrossRoleMismatch
    }

    /// True whenever unresolved role directories must fail closed (multi-role runs or
    /// runs with an explicit workflow target directory, D2).
    public var requiresUnresolvedDirectoryVerification: Bool {
        normalizedTargetDirectory != nil || roles.count > 1
    }

    /// Hard start/resume block under D2: every workflow scenario requires matching working
    /// directories per owning Host (and matching explicit target directory when configured).
    public var blocksStart: Bool {
        deviatesFromTargetDirectory
            || hasCrossRoleMismatch
            || (hasUnresolvedRoles && requiresUnresolvedDirectoryVerification)
    }

    /// Retained for source compatibility with callers checking mismatch gating; under D2
    /// directory mismatches are hard-blocked across all scenarios with no confirmation bypass.
    public var requiresConfirmation: Bool {
        deviatesFromTargetDirectory || hasCrossRoleMismatch
    }

    public static func isStrictScenario(_ scenarioID: String?) -> Bool {
        _ = scenarioID
        return true
    }

    public static func evaluate(
        definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:],
        pinnedAutoCreateDirectories: [UUID: String] = [:],
        homeDirectory: String? = nil,
        homeDirectoriesByHostID: [UUID: String] = [:]
    ) -> Self {
        let activeRoleIDs = definition.agentInstanceIDs
        let activeRoles = definition.agents.filter { activeRoleIDs.contains($0.id) }
        let rawTarget = definition.normalizedWorkingDirectoryInput
        let coordinatorHome = homeDirectoriesByHostID[definition.hostID] ?? homeDirectory
        let normalizedTarget: String? = if let rawTarget {
            nonEmpty(AgentWorkflowDirectoryPath.normalize(rawTarget, homeDirectory: coordinatorHome))
        } else {
            nil
        }

        struct ResolvedEntry {
            let roleID: UUID
            let roleName: String
            let hostID: UUID
            let source: RoleSource
            let rawDirectory: String?
            let normalizedDirectory: String?
            let bindingToken: String
        }

        let resolved: [ResolvedEntry] = activeRoles.map { role in
            if let bound = definition.instance(for: role.id, in: instances) {
                let roleHome = homeDirectoriesByHostID[bound.hostID] ?? (bound.hostID == definition.hostID ? coordinatorHome : nil)
                let raw = nonEmpty(bound.workingDirectory)
                let norm = raw.flatMap { nonEmpty(AgentWorkflowDirectoryPath.normalize($0, homeDirectory: roleHome)) }
                let token = "bound:\(bound.agentID.hostID.uuidString):\(bound.agentID.paneID.uuidString)"
                return ResolvedEntry(
                    roleID: role.id,
                    roleName: role.name,
                    hostID: bound.hostID,
                    source: norm == nil ? .unresolved : .boundAgent,
                    rawDirectory: raw,
                    normalizedDirectory: norm,
                    bindingToken: token
                )
            }
            if let spec = definition.launchSpec(for: role.id) {
                let specHostID = spec.hostID ?? definition.hostID
                let roleHome = homeDirectoriesByHostID[specHostID] ?? (specHostID == definition.hostID ? coordinatorHome : nil)
                let sessionServer = spec.session?.serverID ?? ""
                let sessionID = spec.session?.sessionID.uuidString ?? ""
                let forkToken = switch spec.effectiveMode {
                case .fresh:
                    ""
                case .fork:
                    switch spec.forkSource {
                    case let .role(sourceRoleID):
                        ":fork:role:\(sourceRoleID.uuidString)"
                    case let .agent(target):
                        ":fork:agent:\(target.agentID.hostID.uuidString):\(target.agentID.paneID.uuidString)"
                    case nil:
                        ":fork:none"
                    }
                }
                let token = if spec.hostID != nil {
                    "auto:\(specHostID.uuidString):\(spec.pluginID):\(spec.destination.rawValue):\(sessionServer):\(sessionID)\(forkToken)"
                } else {
                    "auto:\(spec.pluginID):\(spec.destination.rawValue):\(sessionServer):\(sessionID)\(forkToken)"
                }
                let (source, raw): (RoleSource, String?) = if let pinned = nonEmpty(pinnedAutoCreateDirectories[role.id]) {
                    (.autoCreateExplicit, pinned)
                } else {
                    resolveAutoCreateDirectory(
                        for: role.id,
                        spec: spec,
                        definition: definition,
                        instances: instances,
                        sessionDirectories: sessionDirectories
                    )
                }
                let norm = raw.flatMap { nonEmpty(AgentWorkflowDirectoryPath.normalize($0, homeDirectory: roleHome)) }
                return ResolvedEntry(
                    roleID: role.id,
                    roleName: role.name,
                    hostID: specHostID,
                    source: norm == nil ? .unresolved : source,
                    rawDirectory: raw,
                    normalizedDirectory: norm,
                    bindingToken: token
                )
            }
            let targetHostID = definition.agentTargets?[role.id]?.hostID ?? definition.hostID
            let token = if let target = definition.agentTargets?[role.id] {
                "missing:\(target.agentID.hostID.uuidString):\(target.agentID.paneID.uuidString)"
            } else {
                "unbound"
            }
            return ResolvedEntry(
                roleID: role.id,
                roleName: role.name,
                hostID: targetHostID,
                source: .unresolved,
                rawDirectory: nil,
                normalizedDirectory: nil,
                bindingToken: token
            )
        }

        var distinct: [String] = []
        var seen: Set<String> = []
        for entry in resolved {
            if let norm = entry.normalizedDirectory, seen.insert(norm).inserted {
                distinct.append(norm)
            }
        }

        // Uniform per-Host peer comparison (D2): on a single Host all roles share one Host ID
        // (equivalent to `distinct.count > 1`); across multiple Hosts each owning Host enforces
        // strict equality among its own roles so distinct Mac home paths never false-fail.
        let isCrossHost = Set(resolved.map(\.hostID)).count > 1 || resolved.contains { $0.hostID != definition.hostID }
        var dirsByHost: [UUID: Set<String>] = [:]
        for entry in resolved {
            if let norm = entry.normalizedDirectory {
                dirsByHost[entry.hostID, default: []].insert(norm)
            }
        }
        let mismatchedHostIDs = Set(dirsByHost.compactMap { $0.value.count > 1 ? $0.key : nil })
        let hasCrossRoleMismatch = !mismatchedHostIDs.isEmpty
        let deviatesFromTargetDirectory = normalizedTarget != nil
            && resolved.contains { entry in
                guard let norm = entry.normalizedDirectory else { return false }
                let hostTarget = rawTarget.flatMap {
                    nonEmpty(AgentWorkflowDirectoryPath.normalize($0, homeDirectory: homeDirectoriesByHostID[entry.hostID] ?? coordinatorHome))
                } ?? normalizedTarget
                return norm != hostTarget
            }
        let hasUnresolvedRoles = resolved.contains { $0.normalizedDirectory == nil }

        let roleDirectories = resolved.map { entry in
            let hostTarget = rawTarget.flatMap {
                nonEmpty(AgentWorkflowDirectoryPath.normalize($0, homeDirectory: homeDirectoriesByHostID[entry.hostID] ?? coordinatorHome))
            } ?? normalizedTarget
            let differsFromPeers = mismatchedHostIDs.contains(entry.hostID) && entry.normalizedDirectory != nil
            return RoleDirectory(
                roleID: entry.roleID,
                roleName: entry.roleName,
                source: entry.source,
                rawDirectory: entry.rawDirectory,
                normalizedDirectory: entry.normalizedDirectory,
                differsFromTarget: hostTarget != nil && entry.normalizedDirectory != nil && entry.normalizedDirectory != hostTarget,
                differsFromPeers: differsFromPeers,
                hostID: isCrossHost ? entry.hostID : nil
            )
        }

        var lines: [String] = [
            "v1",
            definition.id.uuidString,
            String(definition.revision),
            definition.template?.scenarioID ?? "",
            normalizedTarget ?? "",
        ]
        for entry in resolved {
            lines.append("\(entry.roleID.uuidString)\u{1F}\(entry.bindingToken)\u{1F}\(entry.normalizedDirectory ?? "<unresolved>")")
        }
        let payload = lines.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(payload.utf8))
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined()

        return Self(
            targetDirectory: rawTarget,
            normalizedTargetDirectory: normalizedTarget,
            roles: roleDirectories,
            distinctDirectories: distinct,
            isStrictScenario: isStrictScenario(definition.template?.scenarioID),
            deviatesFromTargetDirectory: deviatesFromTargetDirectory,
            hasCrossRoleMismatch: hasCrossRoleMismatch,
            hasUnresolvedRoles: hasUnresolvedRoles,
            fingerprint: fingerprint
        )
    }

    /// Bounds display paths so start-rejection payloads never exceed `AgentWorkflowWire.maximumEncodedBytes`
    /// even with 32 roles and 4096-byte directories, while keeping the authoritative `fingerprint` intact.
    public func boundedForWire(maxPathUTF8Bytes: Int = 512) -> Self {
        Self(
            targetDirectory: targetDirectory.map { AgentWorkflowDirectoryPath.boundedForDisplay($0, maxUTF8Bytes: maxPathUTF8Bytes) },
            normalizedTargetDirectory: normalizedTargetDirectory.map { AgentWorkflowDirectoryPath.boundedForDisplay($0, maxUTF8Bytes: maxPathUTF8Bytes) },
            roles: roles.map { role in
                RoleDirectory(
                    roleID: role.roleID,
                    roleName: AgentWorkflowWire.boundedName(role.roleName),
                    source: role.source,
                    rawDirectory: role.rawDirectory.map { AgentWorkflowDirectoryPath.boundedForDisplay($0, maxUTF8Bytes: maxPathUTF8Bytes) },
                    normalizedDirectory: role.normalizedDirectory.map { AgentWorkflowDirectoryPath.boundedForDisplay($0, maxUTF8Bytes: maxPathUTF8Bytes) },
                    differsFromTarget: role.differsFromTarget,
                    differsFromPeers: role.differsFromPeers,
                    hostID: role.hostID
                )
            },
            distinctDirectories: distinctDirectories.map { AgentWorkflowDirectoryPath.boundedForDisplay($0, maxUTF8Bytes: maxPathUTF8Bytes) },
            isStrictScenario: isStrictScenario,
            deviatesFromTargetDirectory: deviatesFromTargetDirectory,
            hasCrossRoleMismatch: hasCrossRoleMismatch,
            hasUnresolvedRoles: hasUnresolvedRoles,
            fingerprint: fingerprint
        )
    }

    public func rejectionMessage() -> String {
        let header: String
        if deviatesFromTargetDirectory, let target = normalizedTargetDirectory ?? targetDirectory {
            let boundedTarget = AgentWorkflowDirectoryPath.boundedForDisplay(target, maxUTF8Bytes: 256)
            header = "Participating roles do not match the workflow target directory (\(boundedTarget))."
        } else {
            header = "Participating roles use different working directories."
        }
        let entries = roles.compactMap { role -> String? in
            let dir = role.normalizedDirectory ?? role.rawDirectory
            guard let dir else { return "\(role.roleName): unresolved" }
            let bounded = AgentWorkflowDirectoryPath.boundedForDisplay(dir, maxUTF8Bytes: 200)
            return "\(role.roleName): \(bounded)"
        }
        let footer = "All participating Agents on the same Host must use the same working directory."
        var summary = "\(header) \(footer)"
        guard !entries.isEmpty else { return summary }
        let maxTotalBytes = 2_048
        var listed: [String] = []
        for entry in entries {
            let candidateList = (listed + [entry]).joined(separator: "; ")
            let remaining = entries.count - listed.count - 1
            let suffix = remaining > 0 ? "; +\(remaining) more" : ""
            let candidate = "\(header) Roles: \(candidateList)\(suffix). \(footer)"
            if candidate.utf8.count > maxTotalBytes {
                break
            }
            listed.append(entry)
        }
        if listed.isEmpty {
            return summary
        }
        let omitted = entries.count - listed.count
        let suffix = omitted > 0 ? "; +\(omitted) more" : ""
        summary = "\(header) Roles: \(listed.joined(separator: "; "))\(suffix). \(footer)"
        return summary
    }

    private static func resolveAutoCreateDirectory(
        for roleID: UUID,
        spec: AgentWorkflowAgentLaunchSpec,
        definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        sessionDirectories: [AgentWorkflowSessionReference: String]
    ) -> (RoleSource, String?) {
        if let explicit = nonEmpty(spec.workingDirectory) {
            return (.autoCreateExplicit, explicit)
        }
        if spec.effectiveMode == .fork {
            if spec.destination == .existingRoom {
                guard let session = spec.session else { return (.unresolved, nil) }
                return (.autoCreateExistingRoom, nonEmpty(sessionDirectories[session]))
            }
            if let forkDir = nonEmpty(definition.resolvedForkSourceWorkingDirectory(for: spec, in: instances, sessionDirectories: sessionDirectories)) {
                return (.autoCreateForkSource, forkDir)
            }
        }
        if let target = definition.normalizedWorkingDirectoryInput {
            return (.autoCreateWorkflowTarget, target)
        }
        switch spec.destination {
        case .followBoundRole:
            switch definition.followDestinationSource(for: roleID, in: instances) {
            case let .boundInstance(bound):
                return (.autoCreateFollowBoundRole, nonEmpty(bound.workingDirectory))
            case let .existingRoom(session, explicitDir):
                return (.autoCreateFollowBoundRole, nonEmpty(explicitDir) ?? nonEmpty(sessionDirectories[session]))
            case let .explicitDirectory(explicitDir):
                return (.autoCreateFollowBoundRole, nonEmpty(explicitDir))
            case nil:
                return (.unresolved, nil)
            }
        case .existingRoom:
            guard let session = spec.session else { return (.unresolved, nil) }
            return (.autoCreateExistingRoom, nonEmpty(sessionDirectories[session]))
        case .newRoom:
            return (.unresolved, nil)
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

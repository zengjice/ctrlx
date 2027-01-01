import CtrlxNetworking
import Foundation

package extension AgentWorkflowReadiness {
    var title: String {
        switch self {
        case .ready: "Ready"
        case .busy: "Agent is working; wait before starting."
        case .draft: "The Agent has an unsent draft."
        case .awaitingHuman: "Resolve the Agent’s question or permission request first."
        case .unavailable: "Agent identity or input cannot be verified."
        }
    }

    var shortTitle: String {
        switch self {
        case .ready: "Ready"
        case .busy: "Busy"
        case .draft: "Draft"
        case .awaitingHuman: "Needs reply"
        case .unavailable: "Unavailable"
        }
    }
}

/// Live occupancy snapshot of active/paused workflow runs on one Host.
/// When `.unknown`, automatic recommendation and batch Room fill pause while
/// manual Agent selection remains available with an unverified status indicator.
public enum AgentWorkflowOccupancy: Equatable, Sendable {
    case unknown
    case known([AgentWorkflowRunSummary])

    public init(runs: [AgentWorkflowRunSummary]?) {
        guard let runs else {
            self = .unknown
            return
        }
        let unfinished = runs.filter { !$0.status.isTerminal }
        guard unfinished.allSatisfy({ $0.agentIDs != nil }) else {
            self = .unknown
            return
        }
        self = .known(unfinished)
    }

    public var isKnown: Bool {
        if case .known = self {
            return true
        }
        return false
    }

    public func occupyingRun(for instance: AgentWorkflowInstance) -> AgentWorkflowRunSummary? {
        guard case let .known(runs) = self else { return nil }
        return runs.first { $0.agentIDs?.contains(instance.agentID) == true }
    }
}

/// Pure Room grouping combining `launchCatalog.sessions` with live
/// `AgentWorkflowInstance` entries (degraded gracefully when `launchCatalog`
/// is unavailable on older Hosts or after transient fetch failure).
public struct AgentWorkflowRoomGroup: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let sessionReference: AgentWorkflowSessionReference?
    public let directory: String?
    public let normalizedDirectory: String?
    public let instances: [AgentWorkflowInstance]
    public let readyFreeCount: Int

    public init(
        id: String,
        name: String,
        sessionReference: AgentWorkflowSessionReference?,
        directory: String?,
        normalizedDirectory: String?,
        instances: [AgentWorkflowInstance],
        readyFreeCount: Int
    ) {
        self.id = id
        self.name = name
        self.sessionReference = sessionReference
        self.directory = directory
        self.normalizedDirectory = normalizedDirectory
        self.instances = instances
        self.readyFreeCount = readyFreeCount
    }

    /// Deduplicates instances by stable `AgentID` (preserving first occurrence).
    public static func deduplicated(_ instances: [AgentWorkflowInstance]) -> [AgentWorkflowInstance] {
        var seen: Set<AgentID> = []
        return instances.filter { seen.insert($0.agentID).inserted }
    }

    /// Extracts the Room name prefix from Host-formatted `displayName` (`"room · tab"`).
    public static func roomName(fromDisplayName displayName: String) -> String {
        if let range = displayName.range(of: " · ") {
            let prefix = displayName[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                return prefix
            }
        }
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Room" : trimmed
    }

    /// Extracts the Tab suffix from Host-formatted `displayName` (`"room · tab"`).
    public static func tabName(fromDisplayName displayName: String) -> String {
        if let range = displayName.range(of: " · ") {
            let suffix = displayName[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !suffix.isEmpty {
                return suffix
            }
        }
        return displayName
    }

    public static func isVerifiedReadyAndFree(
        _ instance: AgentWorkflowInstance,
        occupancy: AgentWorkflowOccupancy
    ) -> Bool {
        occupancy.isKnown
            && occupancy.occupyingRun(for: instance) == nil
            && instance.capabilityIssue == nil
            && instance.readiness == .ready
    }

    public static func buildGroups(
        instances: [AgentWorkflowInstance],
        sessions: [AgentWorkflowLaunchCatalog.Session],
        occupancy: AgentWorkflowOccupancy,
        homeDirectory: String?,
        preferredRoomID: String? = nil,
        includeEmptySessions: Bool = true
    ) -> [Self] {
        let uniqueInstances = deduplicated(instances)

        struct Bucket {
            let id: String
            let name: String
            let sessionReference: AgentWorkflowSessionReference?
            var directory: String?
            var instances: [AgentWorkflowInstance] = []
        }

        var bucketsByID: [String: Bucket] = [:]
        var bucketIDByRef: [AgentWorkflowSessionReference: String] = [:]
        var bucketIDsBySessionUUID: [UUID: [String]] = [:]

        for session in sessions {
            let ref = AgentWorkflowSessionReference(session.identity)
            let id = "session:\(ref.serverID):\(ref.sessionID.uuidString)"
            if bucketsByID[id] == nil {
                bucketsByID[id] = Bucket(
                    id: id,
                    name: session.name,
                    sessionReference: ref,
                    directory: session.directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : session.directory
                )
                bucketIDByRef[ref] = id
                bucketIDsBySessionUUID[ref.sessionID, default: []].append(id)
            }
        }

        for instance in uniqueInstances {
            let ref = AgentWorkflowSessionReference(instance.workspacePane)
            let matchedID: String? = if let exact = bucketIDByRef[ref] {
                exact
            } else if let matches = bucketIDsBySessionUUID[ref.sessionID], matches.count == 1 {
                matches[0]
            } else {
                nil
            }

            if let matchedID {
                bucketsByID[matchedID]?.instances.append(instance)
                if bucketsByID[matchedID]?.directory == nil, !instance.workingDirectory.isEmpty {
                    bucketsByID[matchedID]?.directory = instance.workingDirectory
                }
            } else {
                let fallbackName = roomName(fromDisplayName: instance.displayName)
                let id = "session:\(ref.serverID):\(ref.sessionID.uuidString)"
                if bucketsByID[id] == nil {
                    bucketsByID[id] = Bucket(
                        id: id,
                        name: fallbackName,
                        sessionReference: ref,
                        directory: instance.workingDirectory.isEmpty ? nil : instance.workingDirectory
                    )
                    bucketIDByRef[ref] = id
                    bucketIDsBySessionUUID[ref.sessionID, default: []].append(id)
                }
                bucketsByID[id]?.instances.append(instance)
            }
        }

        var groups: [Self] = bucketsByID.values.compactMap { bucket in
            if !includeEmptySessions && bucket.instances.isEmpty {
                return nil
            }
            let normalized = bucket.directory.flatMap { raw -> String? in
                let value = AgentWorkflowDirectoryPath.normalize(raw, homeDirectory: homeDirectory)
                return value.isEmpty ? nil : value
            }
            let readyFree = bucket.instances.count { isVerifiedReadyAndFree($0, occupancy: occupancy) }
            return Self(
                id: bucket.id,
                name: bucket.name,
                sessionReference: bucket.sessionReference,
                directory: bucket.directory,
                normalizedDirectory: normalized,
                instances: bucket.instances,
                readyFreeCount: readyFree
            )
        }

        groups.sort { lhs, rhs in
            let leftPreferred = lhs.id == preferredRoomID
            let rightPreferred = rhs.id == preferredRoomID
            if leftPreferred != rightPreferred {
                return leftPreferred
            }
            if (lhs.readyFreeCount > 0) != (rhs.readyFreeCount > 0) {
                return lhs.readyFreeCount > 0
            }
            if lhs.readyFreeCount != rhs.readyFreeCount {
                return lhs.readyFreeCount > rhs.readyFreeCount
            }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.id < rhs.id
        }
        return groups
    }

    public static func shortenedDisplayPath(_ rawPath: String?, homeDirectory: String?) -> String? {
        guard let rawPath else { return nil }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let home = homeDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !home.isEmpty {
            var cleanHome = home
            while cleanHome.count > 1, cleanHome.hasSuffix("/") {
                cleanHome.removeLast()
            }
            if trimmed == cleanHome {
                return "~"
            }
            if trimmed.hasPrefix(cleanHome + "/") {
                return "~" + String(trimmed.dropFirst(cleanHome.count))
            }
        }
        return trimmed
    }

    /// Groups live instances within a selected Unified Room by `(hostID, normalizedDirectory)`
    /// so multi-worktree Rooms (e.g., `ctrlx` containing `/ctrlx`, `.worktrees/workflow`,
    /// `.worktrees/relay`) offer unambiguous same-directory Quick-Fill choices (D2/D3).
    public static func buildDirectoryGroups(
        instances: [AgentWorkflowInstance],
        occupancy: AgentWorkflowOccupancy,
        homeDirectory: String?,
        homeDirectoriesByHostID: [UUID: String] = [:],
        preferredDirectoryNormalized: String? = nil,
        hostNamesByHostID: [UUID: String] = [:]
    ) -> [Self] {
        let uniqueInstances = deduplicated(instances)
        struct Bucket {
            let id: String
            let hostID: UUID
            let rawDirectory: String
            let normalizedDirectory: String
            var sessionReference: AgentWorkflowSessionReference?
            var instances: [AgentWorkflowInstance] = []
        }
        var bucketsByID: [String: Bucket] = [:]
        for instance in uniqueInstances {
            let hostHome = homeDirectoriesByHostID[instance.hostID] ?? homeDirectory
            let norm = AgentWorkflowDirectoryPath.normalize(instance.workingDirectory, homeDirectory: hostHome)
            guard !norm.isEmpty else { continue }
            let id = "dir:\(instance.hostID.uuidString):\(norm)"
            if bucketsByID[id] == nil {
                bucketsByID[id] = Bucket(
                    id: id,
                    hostID: instance.hostID,
                    rawDirectory: instance.workingDirectory,
                    normalizedDirectory: norm,
                    sessionReference: AgentWorkflowSessionReference(instance.workspacePane)
                )
            }
            bucketsByID[id]?.instances.append(instance)
        }
        let multiHost = Set(bucketsByID.values.map(\.hostID)).count > 1
        var groups: [Self] = bucketsByID.values.map { bucket in
            let hostHome = homeDirectoriesByHostID[bucket.hostID] ?? homeDirectory
            let shortDir = shortenedDisplayPath(bucket.rawDirectory, homeDirectory: hostHome) ?? bucket.rawDirectory
            let label: String = if multiHost, let hostName = hostNamesByHostID[bucket.hostID] {
                "\(shortDir) · \(hostName)"
            } else {
                shortDir
            }
            let readyFree = bucket.instances.count { isVerifiedReadyAndFree($0, occupancy: occupancy) }
            return Self(
                id: bucket.id,
                name: label,
                sessionReference: bucket.sessionReference,
                directory: bucket.rawDirectory,
                normalizedDirectory: bucket.normalizedDirectory,
                instances: bucket.instances,
                readyFreeCount: readyFree
            )
        }
        groups.sort { lhs, rhs in
            let leftPreferred = preferredDirectoryNormalized != nil && lhs.normalizedDirectory == preferredDirectoryNormalized
            let rightPreferred = preferredDirectoryNormalized != nil && rhs.normalizedDirectory == preferredDirectoryNormalized
            if leftPreferred != rightPreferred {
                return leftPreferred
            }
            if (lhs.readyFreeCount > 0) != (rhs.readyFreeCount > 0) {
                return lhs.readyFreeCount > 0
            }
            if lhs.readyFreeCount != rhs.readyFreeCount {
                return lhs.readyFreeCount > rhs.readyFreeCount
            }
            let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.id < rhs.id
        }
        return groups
    }
}

/// Deterministic name-topic and role-keyword affinity used by D5 candidate ranking.
/// Ensures e.g. anchor `main dev` with target role `Reviewer` ranks `main review`
/// ahead of unrelated same-directory tabs like `relay` on first run.
public enum AgentWorkflowCandidateAffinity {
    public struct Score: Comparable, Equatable, Sendable {
        /// 2 = exact topic match (`main dev` <-> `main review`),
        /// 1 = shared leading topic token,
        /// 0 = no topic overlap.
        public let topicMatch: Int
        /// `true` when candidate tab tokens match the target role name or canonical stem.
        public let roleMatch: Bool
        /// `true` when candidate explicitly carries a different role stem (e.g. `dev` when filling `Reviewer`).
        public let conflictingRole: Bool

        public static let zero = Self(topicMatch: 0, roleMatch: false, conflictingRole: false)

        public var strength: Int {
            var total = 0
            if topicMatch == 2 {
                total += 4
            } else if topicMatch == 1 {
                total += 2
            }
            if roleMatch {
                total += 2
            }
            if conflictingRole {
                total -= 1
            }
            return total
        }

        public var hasPositiveAffinity: Bool {
            strength > 0
        }

        /// Smaller sorts FIRST (higher affinity wins).
        public static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.strength != rhs.strength { return lhs.strength > rhs.strength }
            if lhs.topicMatch != rhs.topicMatch { return lhs.topicMatch > rhs.topicMatch }
            if lhs.roleMatch != rhs.roleMatch { return lhs.roleMatch }
            if lhs.conflictingRole != rhs.conflictingRole { return !lhs.conflictingRole }
            return false
        }
    }

    private static let roleStemByToken: [String: String] = [
        "dev": "dev", "developer": "dev", "develop": "dev", "coder": "dev", "coding": "dev",
        "impl": "dev", "implement": "dev", "implementer": "dev", "builder": "dev", "engineer": "dev",
        "开发": "dev", "研发": "dev",
        "review": "review", "reviewer": "review", "rev": "review", "audit": "review", "auditor": "review", "cr": "review",
        "审查": "review", "评审": "review", "复审": "review",
        "test": "test", "tester": "test", "qa": "test", "verify": "test", "verifier": "test", "check": "test",
        "测试": "test", "验证": "test",
        "lead": "lead", "architect": "lead", "planner": "lead", "plan": "lead", "design": "lead", "designer": "lead",
        "架构": "lead", "设计": "lead",
        "release": "release", "publish": "release", "publisher": "release", "deploy": "release", "ops": "release",
        "发布": "release",
        "investigate": "investigate", "investigator": "investigate", "debug": "investigate", "debugger": "investigate",
        "triage": "investigate", "fix": "investigate", "排查": "investigate", "调试": "investigate",
    ]

    private static let neutralSuffixTokens: Set<String> = [
        "agent", "tab", "bot", "session", "worker",
    ]

    public static func evaluate(
        candidateDisplayName: String,
        anchorDisplayNames: [String],
        targetRoleName: String?
    ) -> Score {
        let candidateTab = AgentWorkflowRoomGroup.tabName(fromDisplayName: candidateDisplayName)
        let candidateTokens = tokenize(candidateTab)
        guard !candidateTokens.isEmpty else { return .zero }

        let candidateTopic = topicTokens(from: candidateTokens)
        let candidateRoleStems = Set(candidateTokens.compactMap { roleStemByToken[$0] })

        var bestTopicMatch = 0
        if !candidateTopic.isEmpty {
            for anchorDisplay in anchorDisplayNames {
                let anchorTab = AgentWorkflowRoomGroup.tabName(fromDisplayName: anchorDisplay)
                let anchorTopic = topicTokens(from: tokenize(anchorTab))
                guard !anchorTopic.isEmpty else { continue }
                if candidateTopic == anchorTopic {
                    bestTopicMatch = 2
                    break
                }
                if candidateTopic.first == anchorTopic.first {
                    bestTopicMatch = max(bestTopicMatch, 1)
                }
            }
        }

        let targetTokens = targetRoleName.map { tokenize($0) } ?? []
        let targetStems = Set(targetTokens.compactMap { roleStemByToken[$0] })
        let directRoleTokenHit = !targetTokens.isEmpty && !Set(candidateTokens).isDisjoint(with: Set(targetTokens))
        let stemRoleHit = !targetStems.isEmpty && !candidateRoleStems.isDisjoint(with: targetStems)
        let roleMatch = directRoleTokenHit || stemRoleHit
        let conflictingRole = !roleMatch && !targetStems.isEmpty && !candidateRoleStems.isEmpty

        return Score(topicMatch: bestTopicMatch, roleMatch: roleMatch, conflictingRole: conflictingRole)
    }

    private static func tokenize(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                result.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func topicTokens(from tokens: [String]) -> [String] {
        tokens.filter { token in
            if roleStemByToken[token] != nil || neutralSuffixTokens.contains(token) {
                return false
            }
            if token.unicodeScalars.allSatisfy(CharacterSet.decimalDigits.contains) {
                return false
            }
            return true
        }
    }
}

/// Pure deterministic matcher for Room Quick-Fill, Role Auto-Create fallback,
/// Swap, and Reset — keeping `agentTargets` and `agentLaunchSpecs` consistent.
public enum AgentWorkflowRoleMatcher {
    public struct Plan: Equatable, Sendable {
        public let room: AgentWorkflowRoomGroup
        public let assignedTargets: [UUID: AgentWorkflowTarget]
        public let unfilledRoleIDs: [UUID]
        public let totalActiveRoleCount: Int

        public var appliedBindingsCount: Int {
            assignedTargets.count
        }

        public var isComplete: Bool {
            unfilledRoleIDs.isEmpty
        }
    }

    public enum MatchResult: Equatable, Sendable {
        case occupancyUnknown
        case planned(Plan)
    }

    public static func activeRoles(in definition: AgentWorkflowDefinition) -> [AgentWorkflowParticipant] {
        let activeIDs = definition.agentInstanceIDs
        return definition.agents.filter { activeIDs.contains($0.id) }
    }

    /// Computes a deterministic Directory Quick-Fill plan inside `room` (D2/D3/D5):
    /// - Pauses and returns `.occupancyUnknown` when occupancy is not verified.
    /// - Strictly requires every assigned candidate to match `room.normalizedDirectory` (or
    ///   `explicitTargetDirectory`) on its owning Host — never falling back to a wrong-directory
    ///   candidate (`?? candidates.first` removed per D3).
    /// - Ranks candidates with the unified `AgentWorkflowCandidatePriority` (D5), updating
    ///   the anchor set as each role is assigned so e.g. `Developer -> main dev` then immediately
    ///   matches `Reviewer -> main review` over `relay`.
    public static func plan(
        for definition: AgentWorkflowDefinition,
        originalDefinition: AgentWorkflowDefinition? = nil,
        room: AgentWorkflowRoomGroup,
        instances: [AgentWorkflowInstance],
        occupancy: AgentWorkflowOccupancy,
        homeDirectory: String?,
        homeDirectoriesByHostID: [UUID: String] = [:],
        recentRuns: [AgentWorkflowRecentRun] = [],
        allowedAgentIDs: Set<AgentID>? = nil,
        explicitSelectedAgentIDsByRoleID: [UUID: AgentID] = [:]
    ) -> MatchResult {
        guard occupancy.isKnown else { return .occupancyUnknown }

        let baseline = originalDefinition ?? definition
        let roles = activeRoles(in: definition)
        let uniqueInstances = AgentWorkflowRoomGroup.deduplicated(instances)
        let entryID = entryRoleID(in: definition)
        let orderedRoles: [AgentWorkflowParticipant] = if let entryID, let entry = roles.first(where: { $0.id == entryID }) {
            [entry] + roles.filter { $0.id != entryID }
        } else {
            roles
        }

        let explicitRawTarget = definition.normalizedWorkingDirectoryInput
        let eligibleInRoom = room.instances.compactMap { roomInstance -> AgentWorkflowInstance? in
            guard let live = uniqueInstances.first(where: { $0.agentID == roomInstance.agentID }) else { return nil }
            if let allowedAgentIDs, !allowedAgentIDs.contains(live.agentID) {
                return nil
            }
            guard AgentWorkflowRoomGroup.isVerifiedReadyAndFree(live, occupancy: occupancy) else { return nil }
            let hostHome = homeDirectoriesByHostID[live.hostID] ?? homeDirectory
            let liveNorm = AgentWorkflowDirectoryPath.normalize(live.workingDirectory, homeDirectory: hostHome)
            guard !liveNorm.isEmpty else { return nil }
            if let explicitRawTarget {
                let targetNorm = AgentWorkflowDirectoryPath.normalize(explicitRawTarget, homeDirectory: hostHome)
                guard !targetNorm.isEmpty, liveNorm == targetNorm else { return nil }
            } else if let roomNorm = room.normalizedDirectory, !roomNorm.isEmpty {
                guard liveNorm == roomNorm else { return nil }
            }
            return live
        }

        func preferredPlugin(for roleID: UUID) -> String? {
            if let live = definition.instance(for: roleID, in: uniqueInstances) {
                return live.pluginID
            }
            if let spec = definition.launchSpec(for: roleID) {
                return spec.pluginID
            }
            if let live = baseline.instance(for: roleID, in: uniqueInstances) {
                return live.pluginID
            }
            return baseline.launchSpec(for: roleID)?.pluginID
        }

        func savedAgentID(for roleID: UUID) -> AgentID? {
            baseline.agentTargets?[roleID]?.agentID
                ?? baseline.instance(for: roleID, in: uniqueInstances)?.agentID
        }

        // Reserve AgentIDs already bound to inactive roles so Host `validate()`
        // never rejects duplicate Agent bindings across the definition's full role list.
        let activeRoleIDs = Set(roles.map(\.id))
        var usedAgentIDs = Set(
            definition.agents
                .filter { !activeRoleIDs.contains($0.id) }
                .compactMap { inactive -> AgentID? in
                    if let target = definition.agentTargets?[inactive.id] {
                        return target.agentID
                    }
                    return definition.instance(for: inactive.id, in: uniqueInstances)?.agentID
                }
        )
        var assigned: [UUID: AgentWorkflowTarget] = [:]
        var assignedInstances: [AgentWorkflowInstance] = []
        var lockedDirByHost: [UUID: String] = [:]
        var unfilled: [UUID] = []

        let roomHostID = room.instances.first?.hostID
        // D5 Tier 1 (#9): Preserve explicitly manually selected roles before filling remaining
        // roles so Quick-Fill never overwrites or steals a user's explicit selection — including
        // cross-Host Room selections whose Host differs from the chosen Quick-Fill directory group.
        for role in orderedRoles {
            guard
                let explicitID = explicitSelectedAgentIDsByRoleID[role.id],
                !usedAgentIDs.contains(explicitID),
                let candidate = uniqueInstances.first(where: { $0.agentID == explicitID }) else { continue }
            if let allowedAgentIDs, !allowedAgentIDs.contains(candidate.agentID) {
                continue
            }
            guard AgentWorkflowRoomGroup.isVerifiedReadyAndFree(candidate, occupancy: occupancy) else { continue }
            let hostHome = homeDirectoriesByHostID[candidate.hostID] ?? homeDirectory
            let norm = AgentWorkflowDirectoryPath.normalize(candidate.workingDirectory, homeDirectory: hostHome)
            guard !norm.isEmpty else { continue }
            if let explicitRawTarget {
                let targetNorm = AgentWorkflowDirectoryPath.normalize(explicitRawTarget, homeDirectory: hostHome)
                guard !targetNorm.isEmpty, norm == targetNorm else { continue }
            } else if let roomHostID, candidate.hostID == roomHostID, let roomNorm = room.normalizedDirectory, !roomNorm.isEmpty {
                guard norm == roomNorm else { continue }
            }
            if let existingHostDir = lockedDirByHost[candidate.hostID], existingHostDir != norm {
                continue
            }
            usedAgentIDs.insert(candidate.agentID)
            assigned[role.id] = candidate.target
            assignedInstances.append(candidate)
            lockedDirByHost[candidate.hostID] = norm
        }

        for role in orderedRoles where assigned[role.id] == nil {
            let anchorIDs = Set(assignedInstances.map(\.agentID))
            let anchorNames = assignedInstances.map(\.displayName)
            let anchorSessionRefs = Set(assignedInstances.map { AgentWorkflowSessionReference($0.workspacePane) })
            let sameWorkflowRuns = AgentWorkflowRecentRun.matching(
                recentRuns,
                definitionID: definition.id,
                anchorAgentIDs: anchorIDs
            )
            let otherWorkflowRuns = anchorIDs.isEmpty
                ? []
                : AgentWorkflowRecentRun.matchingOtherWorkflows(
                    recentRuns,
                    excludingDefinitionID: definition.id,
                    anchorAgentIDs: anchorIDs
                )
            let preferredEngine = preferredPlugin(for: role.id)
            let savedID = savedAgentID(for: role.id)

            let candidates = eligibleInRoom.filter { candidate in
                guard !usedAgentIDs.contains(candidate.agentID) else { return false }
                if let hostDir = lockedDirByHost[candidate.hostID] {
                    let hostHome = homeDirectoriesByHostID[candidate.hostID] ?? homeDirectory
                    let norm = AgentWorkflowDirectoryPath.normalize(candidate.workingDirectory, homeDirectory: hostHome)
                    return !norm.isEmpty && norm == hostDir
                }
                return true
            }
            let scored = candidates.map { candidate -> (instance: AgentWorkflowInstance, priority: AgentWorkflowCandidatePriority) in
                let inSameSession = !anchorSessionRefs.isEmpty
                    && anchorSessionRefs.contains(AgentWorkflowSessionReference(candidate.workspacePane))
                let evaluated = AgentWorkflowCandidatePriority.evaluate(
                    instance: candidate,
                    roleID: role.id,
                    roleName: role.name,
                    anchorDisplayNames: anchorNames,
                    explicitSelectedAgentID: nil,
                    inSameSession: inSameSession,
                    preferredPluginID: preferredEngine,
                    savedRoleAgentID: savedID,
                    sameWorkflowRuns: sameWorkflowRuns,
                    otherWorkflowRuns: otherWorkflowRuns,
                    useRecentPartnerRanking: !anchorIDs.isEmpty
                )
                return (candidate, evaluated.priority)
            }.sorted { $0.priority < $1.priority }

            if let chosen = scored.first?.instance {
                usedAgentIDs.insert(chosen.agentID)
                assigned[role.id] = chosen.target
                assignedInstances.append(chosen)
                let hostHome = homeDirectoriesByHostID[chosen.hostID] ?? homeDirectory
                let norm = AgentWorkflowDirectoryPath.normalize(chosen.workingDirectory, homeDirectory: hostHome)
                if !norm.isEmpty {
                    lockedDirByHost[chosen.hostID] = norm
                }
            } else {
                unfilled.append(role.id)
            }
        }

        return .planned(Plan(
            room: room,
            assignedTargets: assigned,
            unfilledRoleIDs: unfilled,
            totalActiveRoleCount: roles.count
        ))
    }

    /// Applies a match plan to `definition`: binds matched roles and clears BOTH
    /// `agentTargets` and `agentLaunchSpecs` for unfilled roles so stale bindings
    /// from another Room are never silently retained.
    public static func apply(
        _ plan: Plan,
        to definition: inout AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance] = []
    ) {
        if !plan.unfilledRoleIDs.isEmpty, definition.usesRoles != true, !instances.isEmpty {
            // Preserve untouched/inactive legacy role bindings before disabling fallback.
            definition.rememberTargets(from: instances)
        }
        for (roleID, target) in plan.assignedTargets {
            definition.bind(target, to: roleID)
        }
        for roleID in plan.unfilledRoleIDs {
            clearAssignment(for: roleID, in: &definition)
        }
        if !plan.unfilledRoleIDs.isEmpty, definition.usesRoles != true {
            // Prevent legacy `instance(for:in:)` fallback from reviving explicitly cleared roles.
            definition.usesRoles = true
        }
    }

    /// Clears both live target and auto-create spec for one role without touching other roles.
    public static func clearAssignment(for roleID: UUID, in definition: inout AgentWorkflowDefinition) {
        definition.setLaunchSpec(nil, for: roleID)
        definition.bind(nil, to: roleID)
        if definition.agentTargets?.isEmpty == true {
            definition.agentTargets = nil
        }
    }

    /// Clears all active role assignments (both live targets and auto-create specs) so the user
    /// can cleanly switch to another working directory under D3's hard directory lock.
    public static func clearAllActiveRoles(
        in definition: inout AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance] = []
    ) -> [UUID] {
        let active = activeRoles(in: definition)
        if definition.usesRoles != true, !instances.isEmpty {
            definition.rememberTargets(from: instances)
        }
        var cleared: [UUID] = []
        for role in active {
            clearAssignment(for: role.id, in: &definition)
            cleared.append(role.id)
        }
        if !cleared.isEmpty, definition.usesRoles != true {
            definition.usesRoles = true
        }
        return cleared
    }

    /// Returns active role IDs that currently have neither a live target nor an auto-create spec.
    public static func unassignedActiveRoleIDs(
        in definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance]
    ) -> [UUID] {
        activeRoles(in: definition).compactMap { role in
            let hasTarget = definition.agentTargets?[role.id] != nil
            let hasLaunchSpec = definition.launchSpec(for: role.id) != nil
            let hasLegacyInstance = definition.usesRoles != true && definition.instance(for: role.id, in: instances) != nil
            return (hasTarget || hasLaunchSpec || hasLegacyInstance) ? nil : role.id
        }
    }

    /// Builds an auto-create spec for an unfilled role inside `room`:
    /// 1. Reuse the role's existing valid auto-create spec (retaining provider & model).
    /// 2. Otherwise use the role's original engine with Host's default provider.
    /// 3. If no original engine was set, use the first available engine with Host's default provider.
    /// Returns `nil` when no suitable available engine exists (requiring manual selection).
    public static func autoCreateSpec(
        for roleID: UUID,
        originalDefinition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        room: AgentWorkflowRoomGroup,
        engines: [AgentWorkflowLaunchCatalog.Engine],
        targetHostID: UUID? = nil,
        coordinatorHostID: UUID? = nil,
        preferredWorkingDirectory: String? = nil
    ) -> AgentWorkflowAgentLaunchSpec? {
        let availableEngines = engines.filter { $0.unavailableReason == nil }
        guard !availableEngines.isEmpty else { return nil }

        let effectiveCoordinatorHostID = coordinatorHostID ?? originalDefinition.hostID
        let isRemoteTarget = (targetHostID != nil && targetHostID != effectiveCoordinatorHostID)
        let resolvedSpecHostID: UUID? = isRemoteTarget ? targetHostID : nil
        let resolvedTargetHostID = targetHostID ?? effectiveCoordinatorHostID

        let preferredDirTrimmed = preferredWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let roomDir = room.directory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitDir: String? = if let preferredDirTrimmed, !preferredDirTrimmed.isEmpty {
            preferredDirTrimmed
        } else if let roomDir, !roomDir.isEmpty {
            roomDir
        } else {
            nil
        }
        let destination: AgentWorkflowAgentLaunchSpec.Destination = if preferredDirTrimmed?.isEmpty == false, roomDir != preferredDirTrimmed {
            .followBoundRole
        } else {
            room.sessionReference != nil ? .existingRoom : .newRoom
        }

        // 1. Reuse existing valid auto-create launchSpec on this role ONLY when targeting the
        // same Host (avoiding leaking another Host's Provider ID or model selection).
        if
            let existingSpec = originalDefinition.launchSpec(for: roleID),
            (existingSpec.hostID ?? effectiveCoordinatorHostID) == resolvedTargetHostID,
            let engine = availableEngines.first(where: { $0.id == existingSpec.pluginID }) {
            let providerValid: Bool = if let providerID = existingSpec.providerID {
                engine.providers.isEmpty
                    || engine.providers.contains(where: { $0.id == providerID })
                    || (engine.id == "antigravity"
                        && (providerID == "adc"
                            || (providerID == "cli" && engine.providers.contains(where: { $0.id == "google" }))))
            } else {
                true
            }
            if providerValid {
                let preservesFork: Bool = if existingSpec.effectiveMode == .fork, engine.supportsFork != false, let forkSource = existingSpec.forkSource {
                    switch forkSource {
                    case let .agent(target):
                        target.hostID == resolvedTargetHostID
                    case let .role(sourceRoleID):
                        sourceRoleID != roleID && originalDefinition.agents.contains { $0.id == sourceRoleID }
                    }
                } else {
                    false
                }
                let preservedDir: String? = if preservesFork, engine.forkRequiresCurrentDirectory == true {
                    existingSpec.workingDirectory
                } else {
                    explicitDir
                }
                let candidate = AgentWorkflowAgentLaunchSpec(
                    pluginID: engine.id,
                    providerID: existingSpec.providerID,
                    modelSelection: existingSpec.modelSelection,
                    destination: destination,
                    session: destination == .existingRoom ? room.sessionReference : nil,
                    workingDirectory: preservedDir,
                    roomName: destination == .newRoom ? room.name : nil,
                    hostID: resolvedSpecHostID,
                    mode: preservesFork ? existingSpec.mode : nil,
                    forkSource: preservesFork ? existingSpec.forkSource : nil,
                    forkModelPolicy: preservesFork ? existingSpec.forkModelPolicy : nil,
                    autoRecycle: existingSpec.autoRecycle
                )
                if (try? candidate.validate(fallbackWorkingDirectory: originalDefinition.normalizedWorkingDirectoryInput)) != nil {
                    return candidate
                }
            }
        }

        // 2. Otherwise prefer the role's original engine. For cross-Host remote targets keep
        // `providerID: nil` (Auto) so the target Host resolves its own directory account binding.
        let uniqueInstances = AgentWorkflowRoomGroup.deduplicated(instances)
        let originalPluginID = originalDefinition.instance(for: roleID, in: uniqueInstances)?.pluginID
            ?? originalDefinition.launchSpec(for: roleID)?.pluginID

        let chosenEngine: AgentWorkflowLaunchCatalog.Engine? = if let originalPluginID {
            availableEngines.first { $0.id == originalPluginID }
        } else {
            availableEngines.first
        }
        guard let engine = chosenEngine else { return nil }

        let candidate = AgentWorkflowAgentLaunchSpec(
            pluginID: engine.id,
            providerID: isRemoteTarget ? nil : engine.defaultProviderID,
            modelSelection: nil,
            destination: destination,
            session: destination == .existingRoom ? room.sessionReference : nil,
            workingDirectory: explicitDir,
            roomName: destination == .newRoom ? room.name : nil,
            hostID: resolvedSpecHostID
        )
        guard (try? candidate.validate(fallbackWorkingDirectory: originalDefinition.normalizedWorkingDirectoryInput)) != nil else {
            return nil
        }
        return candidate
    }

    /// Swaps BOTH live targets and auto-create specs between the two active roles.
    @discardableResult
    public static func swapTwoActiveRoles(in definition: inout AgentWorkflowDefinition) -> Bool {
        let roles = activeRoles(in: definition)
        guard roles.count == 2 else { return false }
        let firstID = roles[0].id
        let secondID = roles[1].id

        let firstTarget = definition.agentTargets?[firstID]
        let secondTarget = definition.agentTargets?[secondID]
        let firstSpec = definition.launchSpec(for: firstID)
        let secondSpec = definition.launchSpec(for: secondID)

        clearAssignment(for: firstID, in: &definition)
        clearAssignment(for: secondID, in: &definition)

        if let secondTarget {
            definition.bind(secondTarget, to: firstID)
        } else if let secondSpec {
            definition.setLaunchSpec(secondSpec, for: firstID)
        }

        if let firstTarget {
            definition.bind(firstTarget, to: secondID)
        } else if let firstSpec {
            definition.setLaunchSpec(firstSpec, for: secondID)
        }
        return true
    }

    /// Restores BOTH live targets and auto-create specs for all roles from `saved`.
    public static func resetRoles(
        in definition: inout AgentWorkflowDefinition,
        to saved: AgentWorkflowDefinition
    ) {
        for role in definition.agents {
            clearAssignment(for: role.id, in: &definition)
            if let target = saved.agentTargets?[role.id] {
                definition.bind(target, to: role.id)
            } else if let spec = saved.launchSpec(for: role.id) {
                definition.setLaunchSpec(spec, for: role.id)
            }
        }
        definition.usesRoles = saved.usesRoles
    }

    public struct AutoCreateTicket: Equatable, Sendable {
        public let roomID: String
        public let generation: Int

        public init(roomID: String, generation: Int) {
            self.roomID = roomID
            self.generation = generation
        }
    }

    /// Applies auto-create specs to `unfilledRoleIDs` ONLY when `ticket` still matches
    /// the current selected Room and role-edit generation, preventing delayed async
    /// catalog responses from configuring roles into a stale Room.
    public static func applyAutoCreateRemaining(
        ticket: AutoCreateTicket,
        currentRoomID: String?,
        currentGeneration: Int,
        unfilledRoleIDs: Set<UUID>,
        room: AgentWorkflowRoomGroup,
        originalDefinition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        engines: [AgentWorkflowLaunchCatalog.Engine],
        targetHostID: UUID? = nil,
        coordinatorHostID: UUID? = nil,
        preferredWorkingDirectory: String? = nil,
        to definition: inout AgentWorkflowDefinition
    ) -> (applied: Bool, filledCount: Int, stillUnfilled: Set<UUID>) {
        guard ticket.generation == currentGeneration, currentRoomID == ticket.roomID, room.id == ticket.roomID else {
            return (false, 0, unfilledRoleIDs)
        }
        var filledCount = 0
        var stillUnfilled: Set<UUID> = []
        for roleID in unfilledRoleIDs {
            if
                let spec = autoCreateSpec(
                    for: roleID,
                    originalDefinition: originalDefinition,
                    instances: instances,
                    room: room,
                    engines: engines,
                    targetHostID: targetHostID,
                    coordinatorHostID: coordinatorHostID,
                    preferredWorkingDirectory: preferredWorkingDirectory
                ) {
                definition.setLaunchSpec(spec, for: roleID)
                filledCount += 1
            } else {
                stillUnfilled.insert(roleID)
            }
        }
        return (true, filledCount, stillUnfilled)
    }

    /// Merges ONLY the roles actually modified in an active Start draft back into a reloaded
    /// configuration (for example after editing and saving the configuration). Enforces per-role
    /// mutual exclusion between live targets and auto-create launch specs, preserves untouched
    /// and newly added roles from `reloaded`, and clears any draft live binding that collides
    /// with another role's AgentID so Host `validate()` can never be violated.
    public static func mergeDraftRoles(
        draftTargets: [UUID: AgentWorkflowTarget]?,
        draftLaunchSpecs: [UUID: AgentWorkflowAgentLaunchSpec]?,
        modifiedRoleIDs: Set<UUID>,
        unfilledRoleIDs: Set<UUID>,
        into reloaded: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance] = []
    ) -> (definition: AgentWorkflowDefinition, unfilledRoleIDs: Set<UUID>, conflictedRoleIDs: Set<UUID>) {
        let resolvedReloaded = (reloaded.usesRoles != true && !instances.isEmpty)
            ? reloaded.resolvingAgents(in: instances)
            : reloaded
        var merged = resolvedReloaded
        let reloadedRoleIDs = Set(resolvedReloaded.agents.map(\.id))
        let activeRoleIDs = resolvedReloaded.agentInstanceIDs
        let applicableModified = modifiedRoleIDs.intersection(reloadedRoleIDs)

        // AgentIDs owned by roles the user did NOT override in StartView (including
        // editor-updated untouched roles and newly added roles).
        var reservedAgentIDs = Set(
            resolvedReloaded.agents
                .filter { !applicableModified.contains($0.id) }
                .compactMap { resolvedReloaded.agentTargets?[$0.id]?.agentID }
        )

        var remainingUnfilled: Set<UUID> = []
        var conflictedRoleIDs: Set<UUID> = []

        for role in resolvedReloaded.agents where applicableModified.contains(role.id) {
            let roleID = role.id
            if let spec = draftLaunchSpecs?[roleID] {
                merged.setLaunchSpec(spec, for: roleID)
            } else if let target = draftTargets?[roleID] {
                if reservedAgentIDs.contains(target.agentID) {
                    clearAssignment(for: roleID, in: &merged)
                    conflictedRoleIDs.insert(roleID)
                    if activeRoleIDs.contains(roleID) {
                        remainingUnfilled.insert(roleID)
                    }
                } else {
                    merged.bind(target, to: roleID)
                    reservedAgentIDs.insert(target.agentID)
                }
            } else if unfilledRoleIDs.contains(roleID) {
                clearAssignment(for: roleID, in: &merged)
                if activeRoleIDs.contains(roleID) {
                    remainingUnfilled.insert(roleID)
                }
            }
        }
        if !remainingUnfilled.isEmpty, merged.usesRoles != true {
            merged.usesRoles = true
        }
        return (merged, remainingUnfilled, conflictedRoleIDs)
    }

    public struct PrebindResult: Equatable, Sendable {
        public let definition: AgentWorkflowDefinition
        public let entryRoleID: UUID?
        public let matchedRoom: AgentWorkflowRoomGroup?
        public let matchedRecentPartnerRoleIDs: [UUID]
        public let matchedPeerRoleIDs: [UUID]
        public let unfilledRoleIDs: [UUID]
        public let clearedConflictingRoleIDs: [UUID]
        public let blockedByInactiveRoleConflict: Bool

        public init(
            definition: AgentWorkflowDefinition,
            entryRoleID: UUID?,
            matchedRoom: AgentWorkflowRoomGroup?,
            matchedRecentPartnerRoleIDs: [UUID] = [],
            matchedPeerRoleIDs: [UUID],
            unfilledRoleIDs: [UUID],
            clearedConflictingRoleIDs: [UUID],
            blockedByInactiveRoleConflict: Bool
        ) {
            self.definition = definition
            self.entryRoleID = entryRoleID
            self.matchedRoom = matchedRoom
            self.matchedRecentPartnerRoleIDs = matchedRecentPartnerRoleIDs
            self.matchedPeerRoleIDs = matchedPeerRoleIDs
            self.unfilledRoleIDs = unfilledRoleIDs
            self.clearedConflictingRoleIDs = clearedConflictingRoleIDs
            self.blockedByInactiveRoleConflict = blockedByInactiveRoleConflict
        }
    }

    /// Resolves the workflow's primary execution role: the entry node's Agent role when
    /// it is an active role, else the first reachable Agent node's role in BFS order from
    /// `entryNodeID`, falling back to the first active role.
    public static func entryRoleID(in definition: AgentWorkflowDefinition) -> UUID? {
        let roles = activeRoles(in: definition)
        guard !roles.isEmpty else { return nil }
        let activeRoleIDs = Set(roles.map(\.id))
        let nodesByID = Dictionary(uniqueKeysWithValues: definition.nodes.map { ($0.id, $0) })
        var outgoing: [UUID: [UUID]] = [:]
        for edge in definition.edges {
            outgoing[edge.source, default: []].append(edge.target)
        }
        var visited: Set<UUID> = []
        var queue: [UUID] = [definition.entryNodeID]
        var cursor = 0
        while cursor < queue.count {
            let nodeID = queue[cursor]
            cursor += 1
            guard visited.insert(nodeID).inserted, let node = nodesByID[nodeID] else { continue }
            if node.kind == .agent, let roleID = node.agentInstanceID, activeRoleIDs.contains(roleID) {
                return roleID
            }
            for next in outgoing[nodeID] ?? [] where !visited.contains(next) {
                queue.append(next)
            }
        }
        return roles.first?.id
    }

    /// Pre-binds `target` to the workflow's entry execution role for a one-off run started
    /// from that Agent (D1/D2/D3/D5):
    /// - Preserves existing auto-create (`agentLaunchSpecs`) on remaining active roles.
    /// - Enforces hard eligibility FIRST: Room membership (`allowedAgentIDs`), same working
    ///   directory on `target.hostID`, and verified ready+free status. Never binds or retains
    ///   a saved binding from a different working directory.
    /// - Ranks eligible candidates strictly by D5 `AgentWorkflowCandidatePriority`
    ///   (same-workflow history -> name/role affinity -> other-workflow history -> saved ->
    ///   same session/engine -> natural name).
    public static func prebindForAgent(
        definition: AgentWorkflowDefinition,
        target: AgentWorkflowTarget,
        instances: [AgentWorkflowInstance],
        occupancy: AgentWorkflowOccupancy,
        sessions: [AgentWorkflowLaunchCatalog.Session] = [],
        homeDirectory: String? = nil,
        homeDirectoriesByHostID: [UUID: String] = [:],
        recentRuns: [AgentWorkflowRecentRun] = [],
        allowedAgentIDs: Set<AgentID>? = nil
    ) -> PrebindResult {
        let roles = activeRoles(in: definition)
        guard let entryID = entryRoleID(in: definition) else {
            return PrebindResult(
                definition: definition,
                entryRoleID: nil,
                matchedRoom: nil,
                matchedRecentPartnerRoleIDs: [],
                matchedPeerRoleIDs: [],
                unfilledRoleIDs: [],
                clearedConflictingRoleIDs: [],
                blockedByInactiveRoleConflict: false
            )
        }

        let uniqueInstances = AgentWorkflowRoomGroup.deduplicated(instances)
        let scopedInstances = allowedAgentIDs.map { allowed in
            uniqueInstances.filter { allowed.contains($0.agentID) }
        } ?? uniqueInstances
        let liveByAgentID = Dictionary(uniqueKeysWithValues: uniqueInstances.map { ($0.agentID, $0) })
        let activeRoleIDs = Set(roles.map(\.id))
        let inactiveAgentIDs = Set(
            definition.agents
                .filter { !activeRoleIDs.contains($0.id) }
                .compactMap { inactive -> AgentID? in
                    if let inactiveTarget = definition.agentTargets?[inactive.id] {
                        return inactiveTarget.agentID
                    }
                    return definition.instance(for: inactive.id, in: uniqueInstances)?.agentID
                }
        )

        if inactiveAgentIDs.contains(target.agentID) {
            return PrebindResult(
                definition: definition,
                entryRoleID: entryID,
                matchedRoom: nil,
                matchedRecentPartnerRoleIDs: [],
                matchedPeerRoleIDs: [],
                unfilledRoleIDs: unassignedActiveRoleIDs(in: definition, instances: uniqueInstances),
                clearedConflictingRoleIDs: [],
                blockedByInactiveRoleConflict: true
            )
        }

        var updated = definition
        updated.bind(target, to: entryID)

        var usedAgentIDs = inactiveAgentIDs
        usedAgentIDs.insert(target.agentID)

        let currentInstance = liveByAgentID[target.agentID]
        let targetHostHome = homeDirectoriesByHostID[target.hostID] ?? homeDirectory
        let preferredDirectoryNorm: String? = {
            if let rawTarget = definition.normalizedWorkingDirectoryInput {
                let norm = AgentWorkflowDirectoryPath.normalize(rawTarget, homeDirectory: targetHostHome)
                if !norm.isEmpty { return norm }
            }
            if let currentInstance {
                let norm = AgentWorkflowDirectoryPath.normalize(currentInstance.workingDirectory, homeDirectory: targetHostHome)
                if !norm.isEmpty { return norm }
            }
            return nil
        }()
        let currentRoom: AgentWorkflowRoomGroup?
        if let currentInstance {
            let groups = AgentWorkflowRoomGroup.buildDirectoryGroups(
                instances: scopedInstances,
                occupancy: occupancy,
                homeDirectory: homeDirectory,
                homeDirectoriesByHostID: homeDirectoriesByHostID,
                preferredDirectoryNormalized: preferredDirectoryNorm
            )
            currentRoom = groups.first { group in
                group.instances.contains { $0.agentID == currentInstance.agentID }
            }
        } else {
            currentRoom = nil
        }

        func isDirectoryEligible(_ candidate: AgentWorkflowInstance) -> Bool {
            let hostHome = homeDirectoriesByHostID[candidate.hostID] ?? homeDirectory
            let norm = AgentWorkflowDirectoryPath.normalize(candidate.workingDirectory, homeDirectory: hostHome)
            guard !norm.isEmpty else { return false }
            if let rawTarget = definition.normalizedWorkingDirectoryInput {
                let targetNorm = AgentWorkflowDirectoryPath.normalize(rawTarget, homeDirectory: hostHome)
                guard !targetNorm.isEmpty, norm == targetNorm else { return false }
            }
            if candidate.hostID == target.hostID {
                guard let preferredDirectoryNorm, norm == preferredDirectoryNorm else { return false }
            }
            return true
        }

        func savedTarget(for roleID: UUID) -> AgentWorkflowTarget? {
            if let existing = definition.agentTargets?[roleID] {
                return existing
            }
            if definition.usesRoles != true {
                return definition.instance(for: roleID, in: uniqueInstances)?.target
            }
            return nil
        }

        func preferredPlugin(for roleID: UUID) -> String? {
            definition.instance(for: roleID, in: uniqueInstances)?.pluginID
        }

        let peerRoles = roles.filter { $0.id != entryID && definition.launchSpec(for: $0.id) == nil }
        let anchorSessionRef = currentInstance.map { AgentWorkflowSessionReference($0.workspacePane) }
        let anchorDisplayNames = currentInstance.map { [$0.displayName] } ?? []

        var assigned: [UUID: AgentWorkflowTarget] = [:]
        var matchedRecentPartners: [UUID] = []
        var newlyMatchedPeers: [UUID] = []

        if occupancy.isKnown, !peerRoles.isEmpty {
            let sameWorkflowRuns = AgentWorkflowRecentRun.matching(
                recentRuns,
                definitionID: definition.id,
                anchorAgentIDs: [target.agentID]
            )
            let otherWorkflowRuns = AgentWorkflowRecentRun.matchingOtherWorkflows(
                recentRuns,
                excludingDefinitionID: definition.id,
                anchorAgentIDs: [target.agentID]
            )
            let eligibleCandidates = scopedInstances.filter { candidate in
                !usedAgentIDs.contains(candidate.agentID)
                    && AgentWorkflowRoomGroup.isVerifiedReadyAndFree(candidate, occupancy: occupancy)
                    && isDirectoryEligible(candidate)
            }
            struct ScoredCandidate {
                let roleIndex: Int
                let roleID: UUID
                let instance: AgentWorkflowInstance
                let priority: AgentWorkflowCandidatePriority
            }
            var scored: [ScoredCandidate] = []
            scored.reserveCapacity(peerRoles.count * eligibleCandidates.count)
            for (roleIndex, role) in peerRoles.enumerated() {
                let preferredEngine = preferredPlugin(for: role.id)
                let savedID = savedTarget(for: role.id)?.agentID
                for candidate in eligibleCandidates {
                    let inSameSession = anchorSessionRef != nil
                        && AgentWorkflowSessionReference(candidate.workspacePane) == anchorSessionRef
                    let evaluated = AgentWorkflowCandidatePriority.evaluate(
                        instance: candidate,
                        roleID: role.id,
                        roleName: role.name,
                        anchorDisplayNames: anchorDisplayNames,
                        explicitSelectedAgentID: nil,
                        inSameSession: inSameSession,
                        preferredPluginID: preferredEngine,
                        savedRoleAgentID: savedID,
                        sameWorkflowRuns: sameWorkflowRuns,
                        otherWorkflowRuns: otherWorkflowRuns,
                        useRecentPartnerRanking: true
                    )
                    scored.append(.init(
                        roleIndex: roleIndex,
                        roleID: role.id,
                        instance: candidate,
                        priority: evaluated.priority
                    ))
                }
            }
            scored.sort { lhs, rhs in
                if lhs.priority != rhs.priority {
                    return lhs.priority < rhs.priority
                }
                return lhs.roleIndex < rhs.roleIndex
            }
            var lockedDirByHost: [UUID: String] = [:]
            if let preferredDirectoryNorm {
                lockedDirByHost[target.hostID] = preferredDirectoryNorm
            }
            for item in scored {
                guard assigned[item.roleID] == nil, !usedAgentIDs.contains(item.instance.agentID) else { continue }
                let hostHome = homeDirectoriesByHostID[item.instance.hostID] ?? homeDirectory
                let norm = AgentWorkflowDirectoryPath.normalize(item.instance.workingDirectory, homeDirectory: hostHome)
                if let hostDir = lockedDirByHost[item.instance.hostID], norm != hostDir {
                    continue
                }
                updated.bind(item.instance.target, to: item.roleID)
                usedAgentIDs.insert(item.instance.agentID)
                assigned[item.roleID] = item.instance.target
                if !norm.isEmpty {
                    lockedDirByHost[item.instance.hostID] = norm
                }
                switch item.priority.tier {
                case .sameWorkflowRecentExactRole, .sameWorkflowRecentCoRunner, .otherWorkflowRecentPartner:
                    matchedRecentPartners.append(item.roleID)
                case .nameAndRoleAffinity, .sameSessionOrEngine, .otherEligible:
                    newlyMatchedPeers.append(item.roleID)
                case .explicitSelection, .savedBinding:
                    break
                }
            }
        }

        // Remaining unmatched peer roles: ONLY preserve a saved binding when it is live,
        // within Room scope, non-colliding, AND directory-compatible (D2/D3); otherwise leave unfilled!
        var unfilled: [UUID] = []
        var clearedConflicting: [UUID] = []
        for role in peerRoles where assigned[role.id] == nil {
            if let saved = savedTarget(for: role.id) {
                let inRoomScope = allowedAgentIDs?.contains(saved.agentID) ?? true
                let liveSaved = liveByAgentID[saved.agentID]
                let directoryCompatible = liveSaved.map(isDirectoryEligible) ?? false
                if !usedAgentIDs.contains(saved.agentID), inRoomScope, directoryCompatible {
                    updated.bind(saved, to: role.id)
                    usedAgentIDs.insert(saved.agentID)
                } else {
                    clearAssignment(for: role.id, in: &updated)
                    unfilled.append(role.id)
                    if usedAgentIDs.contains(saved.agentID) {
                        clearedConflicting.append(role.id)
                    }
                }
            } else {
                clearAssignment(for: role.id, in: &updated)
                unfilled.append(role.id)
            }
        }

        if !unfilled.isEmpty, updated.usesRoles != true {
            for role in definition.agents where !activeRoleIDs.contains(role.id) {
                if
                    updated.agentTargets?[role.id] == nil,
                    updated.launchSpec(for: role.id) == nil,
                    let legacyTarget = definition.instance(for: role.id, in: uniqueInstances)?.target {
                    updated.bind(legacyTarget, to: role.id)
                }
            }
            updated.usesRoles = true
        }

        return PrebindResult(
            definition: updated,
            entryRoleID: entryID,
            matchedRoom: currentRoom,
            matchedRecentPartnerRoleIDs: matchedRecentPartners,
            matchedPeerRoleIDs: newlyMatchedPeers,
            unfilledRoleIDs: unfilled,
            clearedConflictingRoleIDs: clearedConflicting,
            blockedByInactiveRoleConflict: false
        )
    }

    /// Finds a single-click same-directory ready & free Agent suggestion when `roleID`
    /// deviates from the workflow target or peer roles' directory, ranked by D5 priority.
    public static func sameDirectorySuggestion(
        for roleID: UUID,
        definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        occupancy: AgentWorkflowOccupancy,
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:],
        homeDirectory: String?,
        homeDirectoriesByHostID: [UUID: String] = [:],
        recentRuns: [AgentWorkflowRecentRun] = [],
        allowedAgentIDs: Set<AgentID>? = nil
    ) -> AgentWorkflowInstance? {
        guard occupancy.isKnown else { return nil }
        let uniqueInstances = AgentWorkflowRoomGroup.deduplicated(instances)
        let scopedInstances = allowedAgentIDs.map { allowed in
            uniqueInstances.filter { allowed.contains($0.agentID) }
        } ?? uniqueInstances
        let check = AgentWorkflowDirectoryCheck.evaluate(
            definition: definition,
            instances: uniqueInstances,
            sessionDirectories: sessionDirectories,
            homeDirectory: homeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        guard let thisRole = check.roles.first(where: { $0.roleID == roleID }) else { return nil }
        let thisHostID = thisRole.hostID ?? definition.hostID
        let thisHostHome = homeDirectoriesByHostID[thisHostID] ?? homeDirectory

        let targetDir: String?
        if let rawTarget = definition.normalizedWorkingDirectoryInput {
            guard thisRole.differsFromTarget else { return nil }
            targetDir = AgentWorkflowDirectoryPath.normalize(rawTarget, homeDirectory: thisHostHome)
        } else {
            guard thisRole.differsFromPeers else { return nil }
            let otherDirs = Set(
                check.roles
                    .filter { $0.roleID != roleID && ($0.hostID ?? definition.hostID) == thisHostID }
                    .compactMap(\.normalizedDirectory)
            )
            targetDir = otherDirs.count == 1 ? otherDirs.first : nil
        }
        guard let targetDir, !targetDir.isEmpty else { return nil }

        let excludedAgentIDs = Set(
            definition.agents.compactMap { role -> AgentID? in
                definition.agentTargets?[role.id]?.agentID
                    ?? definition.instance(for: role.id, in: uniqueInstances)?.agentID
            }
        )
        let activeRoleIDs = definition.agentInstanceIDs
        let otherBound = definition.agents
            .filter { $0.id != roleID && activeRoleIDs.contains($0.id) }
            .compactMap { definition.instance(for: $0.id, in: uniqueInstances) }
        let anchorIDs = Set(otherBound.map(\.agentID))
        let anchorNames = otherBound.map(\.displayName)
        let anchorSessions = Set(otherBound.map { AgentWorkflowSessionReference($0.workspacePane) })
        let roleName = definition.agents.first { $0.id == roleID }?.name
        let currentPluginID = definition.instance(for: roleID, in: uniqueInstances)?.pluginID
            ?? definition.launchSpec(for: roleID)?.pluginID
        let sameWorkflowRuns = AgentWorkflowRecentRun.matching(recentRuns, definitionID: definition.id, anchorAgentIDs: anchorIDs)
        let otherWorkflowRuns = anchorIDs.isEmpty
            ? []
            : AgentWorkflowRecentRun.matchingOtherWorkflows(recentRuns, excludingDefinitionID: definition.id, anchorAgentIDs: anchorIDs)

        let matching = scopedInstances.filter { instance in
            !excludedAgentIDs.contains(instance.agentID)
                && instance.hostID == thisHostID
                && AgentWorkflowRoomGroup.isVerifiedReadyAndFree(instance, occupancy: occupancy)
                && AgentWorkflowDirectoryPath.normalize(instance.workingDirectory, homeDirectory: thisHostHome) == targetDir
        }
        return matching.min { lhs, rhs in
            let left = AgentWorkflowCandidatePriority.evaluate(
                instance: lhs,
                roleID: roleID,
                roleName: roleName,
                anchorDisplayNames: anchorNames,
                explicitSelectedAgentID: nil,
                inSameSession: anchorSessions.contains(AgentWorkflowSessionReference(lhs.workspacePane)),
                preferredPluginID: currentPluginID,
                savedRoleAgentID: nil,
                sameWorkflowRuns: sameWorkflowRuns,
                otherWorkflowRuns: otherWorkflowRuns,
                useRecentPartnerRanking: !anchorIDs.isEmpty
            ).priority
            let right = AgentWorkflowCandidatePriority.evaluate(
                instance: rhs,
                roleID: roleID,
                roleName: roleName,
                anchorDisplayNames: anchorNames,
                explicitSelectedAgentID: nil,
                inSameSession: anchorSessions.contains(AgentWorkflowSessionReference(rhs.workspacePane)),
                preferredPluginID: currentPluginID,
                savedRoleAgentID: nil,
                sameWorkflowRuns: sameWorkflowRuns,
                otherWorkflowRuns: otherWorkflowRuns,
                useRecentPartnerRanking: !anchorIDs.isEmpty
            ).priority
            return left < right
        }
    }
}

/// Lightweight snapshot of a recent same-workflow run used to recover prior partner bindings
/// without requiring any wire or schema changes.
public struct AgentWorkflowRecentRun: Equatable, Sendable {
    public let runID: UUID
    public let definitionID: UUID
    public let createdAt: Date
    public let agentIDs: [AgentID]
    public let roleAgentIDs: [UUID: AgentID]

    public init(
        runID: UUID,
        definitionID: UUID,
        createdAt: Date,
        agentIDs: [AgentID],
        roleAgentIDs: [UUID: AgentID] = [:]
    ) {
        self.runID = runID
        self.definitionID = definitionID
        self.createdAt = createdAt
        self.agentIDs = agentIDs
        self.roleAgentIDs = roleAgentIDs
    }

    /// Filters, deduplicates by `runID`, and stably orders runs for `definitionID`.
    /// When `anchorAgentIDs` is non-empty, retains only runs overlapping `anchorAgentIDs`
    /// and prefers higher anchor overlap before newer `createdAt`.
    public static func matching(
        _ runs: [Self],
        definitionID: UUID,
        anchorAgentIDs: Set<AgentID>
    ) -> [Self] {
        let scored: [(offset: Int, overlap: Int, run: Self)] = runs.enumerated().compactMap { offset, run in
            guard run.definitionID == definitionID, !run.agentIDs.isEmpty else { return nil }
            if anchorAgentIDs.isEmpty {
                return (offset, 0, run)
            }
            let overlap = Set(run.agentIDs).intersection(anchorAgentIDs).count
            guard overlap > 0 else { return nil }
            return (offset, overlap, run)
        }
        let sorted = scored.sorted { lhs, rhs in
            if lhs.overlap != rhs.overlap {
                return lhs.overlap > rhs.overlap
            }
            if lhs.run.createdAt != rhs.run.createdAt {
                return lhs.run.createdAt > rhs.run.createdAt
            }
            return lhs.offset < rhs.offset
        }
        var deduplicated: [Self] = []
        var indexByRunID: [UUID: Int] = [:]
        for item in sorted {
            if let existingIndex = indexByRunID[item.run.runID] {
                if deduplicated[existingIndex].roleAgentIDs.isEmpty, !item.run.roleAgentIDs.isEmpty {
                    let existing = deduplicated[existingIndex]
                    deduplicated[existingIndex] = Self(
                        runID: existing.runID,
                        definitionID: existing.definitionID,
                        createdAt: existing.createdAt,
                        agentIDs: existing.agentIDs,
                        roleAgentIDs: item.run.roleAgentIDs
                    )
                }
            } else {
                indexByRunID[item.run.runID] = deduplicated.count
                deduplicated.append(item.run)
            }
        }
        return deduplicated
    }

    /// Filters, deduplicates by `runID`, and orders runs from OTHER workflows
    /// (`run.definitionID != excludingDefinitionID`) overlapping `anchorAgentIDs` (D5 Priority 5).
    public static func matchingOtherWorkflows(
        _ runs: [Self],
        excludingDefinitionID: UUID,
        anchorAgentIDs: Set<AgentID>
    ) -> [Self] {
        guard !anchorAgentIDs.isEmpty else { return [] }
        let scored: [(offset: Int, overlap: Int, run: Self)] = runs.enumerated().compactMap { offset, run in
            guard run.definitionID != excludingDefinitionID, !run.agentIDs.isEmpty else { return nil }
            let overlap = Set(run.agentIDs).intersection(anchorAgentIDs).count
            guard overlap > 0 else { return nil }
            return (offset, overlap, run)
        }
        let sorted = scored.sorted { lhs, rhs in
            if lhs.overlap != rhs.overlap {
                return lhs.overlap > rhs.overlap
            }
            if lhs.run.createdAt != rhs.run.createdAt {
                return lhs.run.createdAt > rhs.run.createdAt
            }
            return lhs.offset < rhs.offset
        }
        var seen: Set<UUID> = []
        return sorted.compactMap { seen.insert($0.run.runID).inserted ? $0.run : nil }
    }
}

/// Loads recent same-workflow partner snapshots from already-fetched run summaries,
/// with zero extra RPCs for 2-role workflows and bounded concurrent `.runDefinition`
/// hydration (max 3 runs, ~1s shared timeout cap) for 3+ role workflows.
public enum AgentWorkflowRecentRunLoader {
    public static let maximumHydratedRuns = 3
    public static let hydrationTimeout: Duration = .seconds(1)

    public static func baselineRuns(
        for definitionID: UUID,
        from runs: [AgentWorkflowRunSummary],
        anchorAgentIDs: Set<AgentID> = []
    ) -> [AgentWorkflowRecentRun] {
        let converted = runs.compactMap { summary -> AgentWorkflowRecentRun? in
            guard
                summary.definitionID == definitionID,
                let ids = summary.agentIDs,
                !ids.isEmpty else { return nil }
            return AgentWorkflowRecentRun(
                runID: summary.id,
                definitionID: summary.definitionID,
                createdAt: summary.createdAt,
                agentIDs: ids
            )
        }
        return AgentWorkflowRecentRun.matching(converted, definitionID: definitionID, anchorAgentIDs: anchorAgentIDs)
    }

    /// Converts all run summaries (both current and other workflows) for D5 cross-workflow
    /// partner matching with zero extra RPCs.
    public static func allBaselineRuns(
        from runs: [AgentWorkflowRunSummary]
    ) -> [AgentWorkflowRecentRun] {
        var seen: Set<UUID> = []
        return runs
            .sorted { $0.createdAt > $1.createdAt }
            .compactMap { summary -> AgentWorkflowRecentRun? in
                guard let ids = summary.agentIDs, !ids.isEmpty, seen.insert(summary.id).inserted else { return nil }
                return AgentWorkflowRecentRun(
                    runID: summary.id,
                    definitionID: summary.definitionID,
                    createdAt: summary.createdAt,
                    agentIDs: ids
                )
            }
    }

    public static func extractRoleAgentIDs(
        from definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance]
    ) -> [UUID: AgentID] {
        var mapping: [UUID: AgentID] = [:]
        for role in AgentWorkflowRoleMatcher.activeRoles(in: definition) {
            if
                let agentID = definition.agentTargets?[role.id]?.agentID
                ?? definition.instance(for: role.id, in: instances)?.agentID {
                mapping[role.id] = agentID
            }
        }
        return mapping
    }

    public static func load(
        for definition: AgentWorkflowDefinition,
        runs: [AgentWorkflowRunSummary],
        instances: [AgentWorkflowInstance],
        occupancy: AgentWorkflowOccupancy,
        anchorAgentIDs: Set<AgentID>,
        excludedCandidateAgentIDs: Set<AgentID> = [],
        peerRoleCount: Int,
        timeout: Duration = hydrationTimeout,
        sleep: @Sendable @escaping (Duration) async throws -> Void = { try await ContinuousClock().sleep(for: $0) },
        fetchRunDefinition: @Sendable @escaping (UUID) async throws -> AgentWorkflowDefinition?
    ) async throws -> [AgentWorkflowRecentRun] {
        let baseline = baselineRuns(for: definition.id, from: runs, anchorAgentIDs: anchorAgentIDs)
        guard occupancy.isKnown, !baseline.isEmpty, peerRoleCount > 0 else {
            return baseline
        }

        let uniqueInstances = AgentWorkflowRoomGroup.deduplicated(instances)
        let liveByAgentID = Dictionary(uniqueKeysWithValues: uniqueInstances.map { ($0.agentID, $0) })
        let activeRoleIDs = Set(AgentWorkflowRoleMatcher.activeRoles(in: definition).map(\.id))
        let inactiveAgentIDs = Set(
            definition.agents
                .filter { !activeRoleIDs.contains($0.id) }
                .compactMap { inactive -> AgentID? in
                    definition.agentTargets?[inactive.id]?.agentID
                        ?? definition.instance(for: inactive.id, in: uniqueInstances)?.agentID
                }
        )
        let excludedFromCandidates = anchorAgentIDs.union(inactiveAgentIDs).union(excludedCandidateAgentIDs)

        var runIDsToHydrate: [UUID] = []
        for run in baseline {
            var seenOther: Set<AgentID> = []
            for id in run.agentIDs where !excludedFromCandidates.contains(id) {
                guard let live = liveByAgentID[id], AgentWorkflowRoomGroup.isVerifiedReadyAndFree(live, occupancy: occupancy) else {
                    continue
                }
                seenOther.insert(id)
            }
            let needsExactRoleMapping = peerRoleCount >= 2
                ? !seenOther.isEmpty
                : (anchorAgentIDs.isEmpty ? seenOther.count >= 3 : seenOther.count >= 2)
            if needsExactRoleMapping {
                runIDsToHydrate.append(run.runID)
                if runIDsToHydrate.count >= maximumHydratedRuns {
                    break
                }
            }
        }

        guard !runIDsToHydrate.isEmpty else {
            return baseline
        }

        enum HydrationEvent: Sendable {
            case definition(UUID, AgentWorkflowDefinition?)
            case timeout
        }

        var hydratedByRunID: [UUID: [UUID: AgentID]] = [:]
        await withTaskGroup(of: HydrationEvent.self) { group in
            for runID in runIDsToHydrate {
                group.addTask {
                    do {
                        let loaded = try await fetchRunDefinition(runID)
                        return .definition(runID, loaded)
                    } catch {
                        return .definition(runID, nil)
                    }
                }
            }
            group.addTask {
                try? await sleep(timeout)
                return .timeout
            }
            var remaining = runIDsToHydrate.count
            while remaining > 0, let event = await group.next() {
                switch event {
                case let .definition(runID, loadedDefinition):
                    remaining -= 1
                    if let loadedDefinition {
                        hydratedByRunID[runID] = extractRoleAgentIDs(from: loadedDefinition, instances: uniqueInstances)
                    }
                case .timeout:
                    group.cancelAll()
                    return
                }
            }
            group.cancelAll()
        }
        try Task.checkCancellation()

        return baseline.map { run in
            guard let mapping = hydratedByRunID[run.runID], !mapping.isEmpty else { return run }
            return AgentWorkflowRecentRun(
                runID: run.runID,
                definitionID: run.definitionID,
                createdAt: run.createdAt,
                agentIDs: run.agentIDs,
                roleAgentIDs: mapping
            )
        }
    }
}

/// Unified D5 8-tier candidate ranking shared by automatic prebinding, Recommended,
/// the `Change Agent` picker, same-directory suggestions, and Directory Quick-Fill.
/// Hard eligibility (Room membership, same working directory per Host, readiness, occupancy)
/// is filtered BEFORE ranking.
/// 0. Explicit manual selection for this run
/// 1. Same-workflow recent partner (exact `roleID`)
/// 2. Same-workflow recent co-runner
/// 3. Anchor topic name & target role affinity (e.g. `main dev` -> `main review` over `relay`)
/// 4. Other-workflow recent partner
/// 5. Saved default binding
/// 6. Same physical session or preferred engine
/// 7. Remaining eligible candidates (natural display name -> stable AgentID)
public struct AgentWorkflowCandidatePriority: Comparable, Equatable, Sendable {
    public enum Tier: Int, Comparable, Equatable, Sendable {
        case explicitSelection = 0
        case sameWorkflowRecentExactRole = 1
        case sameWorkflowRecentCoRunner = 2
        case nameAndRoleAffinity = 3
        case otherWorkflowRecentPartner = 4
        case savedBinding = 5
        case sameSessionOrEngine = 6
        case otherEligible = 7

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public let tier: Tier
    public let recentRunRank: Int
    public let affinity: AgentWorkflowCandidateAffinity.Score
    public let otherWorkflowRunRank: Int
    public let isSavedBinding: Bool
    public let inSameSession: Bool
    public let matchesPreferredEngine: Bool
    public let naturalDisplayName: String
    public let agentIDKey: String

    /// Semantic ranking without name/ID tie-breaking, for section ordering.
    public var semanticPriority: Self {
        Self(
            tier: tier,
            recentRunRank: recentRunRank,
            affinity: affinity,
            otherWorkflowRunRank: otherWorkflowRunRank,
            isSavedBinding: isSavedBinding,
            inSameSession: inSameSession,
            matchesPreferredEngine: matchesPreferredEngine,
            naturalDisplayName: "",
            agentIDKey: ""
        )
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
        if lhs.recentRunRank != rhs.recentRunRank { return lhs.recentRunRank < rhs.recentRunRank }
        if lhs.affinity != rhs.affinity { return lhs.affinity < rhs.affinity }
        if lhs.otherWorkflowRunRank != rhs.otherWorkflowRunRank { return lhs.otherWorkflowRunRank < rhs.otherWorkflowRunRank }
        if lhs.isSavedBinding != rhs.isSavedBinding { return lhs.isSavedBinding }
        if lhs.inSameSession != rhs.inSameSession { return lhs.inSameSession }
        if lhs.matchesPreferredEngine != rhs.matchesPreferredEngine { return lhs.matchesPreferredEngine }
        let nameOrder = lhs.naturalDisplayName.localizedStandardCompare(rhs.naturalDisplayName)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        return lhs.agentIDKey < rhs.agentIDKey
    }

    /// Resolves per-Host reference working directories for D2/D3 eligibility filtering:
    /// explicit workflow target (normalized per Host) > pinned anchor Agent on that Host >
    /// unambiguous other active roles on that Host.
    public static func referenceDirectoriesByHostID(
        definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        directoryCheck: AgentWorkflowDirectoryCheck? = nil,
        pinnedAnchorAgentID: AgentID? = nil,
        excludingRoleID: UUID? = nil,
        homeDirectory: String? = nil,
        homeDirectoriesByHostID: [UUID: String] = [:]
    ) -> [UUID: (normalized: String, raw: String?)] {
        var result: [UUID: (normalized: String, raw: String?)] = [:]
        let rawTarget = definition.normalizedWorkingDirectoryInput

        // Collect all relevant Host IDs from instances, home maps, and definition.
        var hostIDs: Set<UUID> = [definition.hostID]
        for instance in instances {
            hostIDs.insert(instance.hostID)
        }
        for hostID in homeDirectoriesByHostID.keys {
            hostIDs.insert(hostID)
        }
        if let rawTarget {
            for hostID in hostIDs {
                let hostHome = homeDirectoriesByHostID[hostID] ?? (hostID == definition.hostID ? homeDirectory : nil)
                let norm = AgentWorkflowDirectoryPath.normalize(rawTarget, homeDirectory: hostHome)
                if !norm.isEmpty {
                    result[hostID] = (norm, rawTarget)
                }
            }
            return result
        }

        if
            let pinnedAnchorAgentID,
            let pinned = instances.first(where: { $0.agentID == pinnedAnchorAgentID }) {
            let hostHome = homeDirectoriesByHostID[pinned.hostID] ?? (pinned.hostID == definition.hostID ? homeDirectory : nil)
            let norm = AgentWorkflowDirectoryPath.normalize(pinned.workingDirectory, homeDirectory: hostHome)
            if !norm.isEmpty {
                result[pinned.hostID] = (norm, pinned.workingDirectory)
            }
        }

        let check = directoryCheck ?? AgentWorkflowDirectoryCheck.evaluate(
            definition: definition,
            instances: instances,
            homeDirectory: homeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        var byHost: [UUID: [(norm: String, raw: String?)]] = [:]
        for role in check.roles where role.roleID != excludingRoleID {
            guard let norm = role.normalizedDirectory, !norm.isEmpty else { continue }
            let hostID = role.hostID ?? definition.hostID
            byHost[hostID, default: []].append((norm, role.rawDirectory))
        }
        for (hostID, entries) in byHost where result[hostID] == nil {
            let distinct = Set(entries.map(\.norm))
            if distinct.count == 1, let first = entries.first {
                result[hostID] = (first.norm, first.raw)
            }
        }
        return result
    }

    /// Resolves the Coordinator/anchor reference directory for display and single-Host checks.
    public static func referenceDirectory(
        definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        directoryCheck: AgentWorkflowDirectoryCheck? = nil,
        pinnedAnchorAgentID: AgentID? = nil,
        excludingRoleID: UUID? = nil,
        preferredRoom: AgentWorkflowRoomGroup? = nil,
        homeDirectory: String? = nil,
        homeDirectoriesByHostID: [UUID: String] = [:]
    ) -> (normalized: String, raw: String?)? {
        let byHost = referenceDirectoriesByHostID(
            definition: definition,
            instances: instances,
            directoryCheck: directoryCheck,
            pinnedAnchorAgentID: pinnedAnchorAgentID,
            excludingRoleID: excludingRoleID,
            homeDirectory: homeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        if let pinnedAnchorAgentID, let pinned = instances.first(where: { $0.agentID == pinnedAnchorAgentID }), let found = byHost[pinned.hostID] {
            return found
        }
        if let local = byHost[definition.hostID] {
            return local
        }
        if byHost.count == 1, let only = byHost.values.first {
            return only
        }
        if let preferredRoom, let norm = preferredRoom.normalizedDirectory, !norm.isEmpty {
            return (norm, preferredRoom.directory)
        }
        return nil
    }

    public static func evaluate(
        instance: AgentWorkflowInstance,
        roleID: UUID,
        roleName: String? = nil,
        anchorDisplayNames: [String] = [],
        explicitSelectedAgentID: AgentID? = nil,
        inSameSession: Bool = false,
        preferredPluginID: String? = nil,
        savedRoleAgentID: AgentID? = nil,
        sameWorkflowRuns: [AgentWorkflowRecentRun] = [],
        otherWorkflowRuns: [AgentWorkflowRecentRun] = [],
        useRecentPartnerRanking: Bool = true
    ) -> (priority: Self, reason: AgentWorkflowAgentPickerModel.RecommendationReason?) {
        let isExplicit = explicitSelectedAgentID == instance.agentID
        let sameEngine = preferredPluginID != nil && instance.pluginID == preferredPluginID
        let isSaved = savedRoleAgentID == instance.agentID
        let affinity = AgentWorkflowCandidateAffinity.evaluate(
            candidateDisplayName: instance.displayName,
            anchorDisplayNames: anchorDisplayNames,
            targetRoleName: roleName
        )

        var exactRoleRunRank: Int?
        var coRunnerRunRank: Int?
        var otherRunRank: Int?
        if useRecentPartnerRanking {
            for (index, run) in sameWorkflowRuns.enumerated() {
                if exactRoleRunRank == nil, run.roleAgentIDs[roleID] == instance.agentID {
                    exactRoleRunRank = index
                }
                if coRunnerRunRank == nil, run.agentIDs.contains(instance.agentID) {
                    coRunnerRunRank = index
                }
            }
            for (index, run) in otherWorkflowRuns.enumerated() where run.agentIDs.contains(instance.agentID) {
                otherRunRank = index
                break
            }
        }

        let tier: Tier
        let recentRank: Int
        let reason: AgentWorkflowAgentPickerModel.RecommendationReason?
        if isExplicit {
            tier = .explicitSelection
            recentRank = 0
            reason = .explicitSelection
        } else if let exactRoleRunRank {
            tier = .sameWorkflowRecentExactRole
            recentRank = exactRoleRunRank
            reason = .recentPartnerExactRole
        } else if let coRunnerRunRank {
            tier = .sameWorkflowRecentCoRunner
            recentRank = coRunnerRunRank
            reason = .recentPartner
        } else if affinity.hasPositiveAffinity {
            tier = .nameAndRoleAffinity
            recentRank = .max
            reason = .nameAndRoleMatch
        } else if let otherRunRank {
            tier = .otherWorkflowRecentPartner
            recentRank = otherRunRank
            reason = .otherWorkflowPartner
        } else if isSaved {
            tier = .savedBinding
            recentRank = .max
            reason = .savedBinding
        } else if inSameSession || sameEngine {
            tier = .sameSessionOrEngine
            recentRank = .max
            if inSameSession {
                reason = sameEngine ? .sameSessionSameEngine : .sameSession
            } else {
                reason = nil
            }
        } else {
            tier = .otherEligible
            recentRank = .max
            reason = nil
        }

        let tabName = AgentWorkflowRoomGroup.tabName(fromDisplayName: instance.displayName)
        let idKey = "\(instance.agentID.hostID.uuidString):\(instance.agentID.paneID.uuidString)"
        return (
            Self(
                tier: tier,
                recentRunRank: recentRank,
                affinity: affinity,
                otherWorkflowRunRank: otherRunRank ?? .max,
                isSavedBinding: isSaved,
                inSameSession: inSameSession,
                matchesPreferredEngine: sameEngine,
                naturalDisplayName: tabName,
                agentIDKey: idKey
            ),
            reason
        )
    }
}

/// Pure ranking, filtering, and Room-grouping model shared by Mac Popover and iOS Sheet Agent pickers.
public struct AgentWorkflowAgentPickerModel: Equatable, Sendable {
    public enum RecommendationReason: Equatable, Sendable {
        case explicitSelection
        case recentPartnerExactRole
        case recentPartner
        case nameAndRoleMatch
        case otherWorkflowPartner
        case savedBinding
        case sameSessionSameEngine
        case sameSession
        case sameDirectory

        public var badgeTitle: String {
            switch self {
            case .explicitSelection: "Selected"
            case .recentPartnerExactRole, .recentPartner: "Recent partner"
            case .nameAndRoleMatch: "Best match"
            case .otherWorkflowPartner: "Past partner"
            case .savedBinding: "Saved"
            case .sameSessionSameEngine: "Same folder session · Same engine"
            case .sameSession: "Same folder session"
            case .sameDirectory: "Same working folder"
            }
        }
    }

    public struct RoomSection: Equatable, Identifiable, Sendable {
        public let id: String
        public let roomName: String
        public let displayDirectory: String?
        public let instances: [AgentWorkflowInstance]
        public let availableCount: Int
    }

    public let referenceDirectory: String?
    public let referenceDisplayDirectory: String?
    public let lockedDirectoryByHostID: [UUID: String]
    public let excludedByDirectoryCount: Int
    public let availablePluginIDs: [String]
    public let recommended: [AgentWorkflowInstance]
    public let roomSections: [RoomSection]
    public let unavailableOrOccupied: [AgentWorkflowInstance]
    public let reasonsByAgentID: [AgentID: RecommendationReason]
    public let totalCandidateCount: Int
    public let occupancyKnown: Bool

    public var primaryVisibleInstances: [AgentWorkflowInstance] {
        recommended + roomSections.flatMap(\.instances)
    }

    public func keyboardNavigableInstances(includingUnavailable: Bool) -> [AgentWorkflowInstance] {
        if includingUnavailable {
            return primaryVisibleInstances + unavailableOrOccupied
        }
        return primaryVisibleInstances
    }

    public static func build(
        instances: [AgentWorkflowInstance],
        definition: AgentWorkflowDefinition,
        roleID: UUID,
        occupancy: AgentWorkflowOccupancy,
        sessions: [AgentWorkflowLaunchCatalog.Session] = [],
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:],
        homeDirectory: String? = nil,
        homeDirectoriesByHostID: [UUID: String] = [:],
        preferredRoomID: String? = nil,
        savedDefinition: AgentWorkflowDefinition? = nil,
        historyAnchorAgentID: AgentID? = nil,
        explicitSelectedAgentID: AgentID? = nil,
        recentRuns: [AgentWorkflowRecentRun] = [],
        searchQuery: String = "",
        availableOnly: Bool = true,
        sameDirectoryOnly: Bool = true,
        selectedPluginID: String? = nil,
        hostNamesByHostID: [UUID: String] = [:],
        allowedAgentIDs: Set<AgentID>? = nil
    ) -> Self {
        let uniqueInstances = AgentWorkflowRoomGroup.deduplicated(instances)
        let scopedInstances = allowedAgentIDs.map { allowed in
            uniqueInstances.filter { allowed.contains($0.agentID) }
        } ?? uniqueInstances
        let otherAgentIDs = Set(
            definition.agents
                .filter { $0.id != roleID }
                .compactMap { other -> AgentID? in
                    if let target = definition.agentTargets?[other.id] {
                        return target.agentID
                    }
                    return definition.instance(for: other.id, in: uniqueInstances)?.agentID
                }
        )
        let allNonCollidingCandidates = scopedInstances.filter { !otherAgentIDs.contains($0.agentID) }

        let activeRoleIDs = definition.agentInstanceIDs
        let otherBoundActiveInstances = definition.agents
            .filter { $0.id != roleID && activeRoleIDs.contains($0.id) }
            .compactMap { other -> AgentWorkflowInstance? in
                definition.instance(for: other.id, in: uniqueInstances)
            }
        let otherBoundActiveAgentIDs = Set(otherBoundActiveInstances.map(\.agentID))
        let pinnedAnchorAgentID: AgentID? = if let historyAnchorAgentID, otherBoundActiveAgentIDs.contains(historyAnchorAgentID) {
            historyAnchorAgentID
        } else {
            nil
        }
        let anchorAgentIDs: Set<AgentID> = if let pinnedAnchorAgentID {
            [pinnedAnchorAgentID]
        } else {
            otherBoundActiveAgentIDs
        }
        let anchorInstances: [AgentWorkflowInstance] = if let pinnedAnchorAgentID, let pinned = otherBoundActiveInstances.first(where: { $0.agentID == pinnedAnchorAgentID }) {
            [pinned]
        } else {
            otherBoundActiveInstances
        }
        let anchorDisplayNames = anchorInstances.map(\.displayName)
        let anchorSessionRefs = Set(anchorInstances.map { AgentWorkflowSessionReference($0.workspacePane) })

        let directoryCheck = AgentWorkflowDirectoryCheck.evaluate(
            definition: definition,
            instances: uniqueInstances,
            sessionDirectories: sessionDirectories,
            homeDirectory: homeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        let refDirsByHost = AgentWorkflowCandidatePriority.referenceDirectoriesByHostID(
            definition: definition,
            instances: uniqueInstances,
            directoryCheck: directoryCheck,
            pinnedAnchorAgentID: pinnedAnchorAgentID,
            excludingRoleID: roleID,
            homeDirectory: homeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )
        let referenceDir = AgentWorkflowCandidatePriority.referenceDirectory(
            definition: definition,
            instances: uniqueInstances,
            directoryCheck: directoryCheck,
            pinnedAnchorAgentID: pinnedAnchorAgentID,
            excludingRoleID: roleID,
            homeDirectory: homeDirectory,
            homeDirectoriesByHostID: homeDirectoriesByHostID
        )

        // D3 hard eligibility gate: when a Host already has a locked directory (from explicit
        // target or other active roles on that Host), exclude different-directory candidates on that Host.
        var excludedByDir = 0
        let candidates: [AgentWorkflowInstance] = if sameDirectoryOnly, !refDirsByHost.isEmpty {
            allNonCollidingCandidates.filter { instance in
                guard let hostRef = refDirsByHost[instance.hostID] else {
                    // Cross-Host unlocked Host remains freely selectable (D2).
                    return true
                }
                let hostHome = homeDirectoriesByHostID[instance.hostID] ?? (instance.hostID == definition.hostID ? homeDirectory : nil)
                let norm = AgentWorkflowDirectoryPath.normalize(instance.workingDirectory, homeDirectory: hostHome)
                if norm == hostRef.normalized {
                    return true
                }
                excludedByDir += 1
                return false
            }
        } else {
            allNonCollidingCandidates
        }

        let allInstanceGroups = AgentWorkflowRoomGroup.buildGroups(
            instances: uniqueInstances,
            sessions: sessions,
            occupancy: occupancy,
            homeDirectory: homeDirectory,
            preferredRoomID: preferredRoomID,
            includeEmptySessions: false
        )
        let roomIDByAnyAgentID: [AgentID: String] = Dictionary(
            uniqueKeysWithValues: allInstanceGroups.flatMap { group in
                group.instances.map { ($0.agentID, group.id) }
            }
        )
        let effectivePreferredRoomID: String? = {
            if let preferredRoomID {
                return preferredRoomID
            }
            if let pinnedAnchorAgentID, let pinnedRoomID = roomIDByAnyAgentID[pinnedAnchorAgentID] {
                return pinnedRoomID
            }
            let anchorRoomIDs = Set(otherBoundActiveAgentIDs.compactMap { roomIDByAnyAgentID[$0] })
            return anchorRoomIDs.count == 1 ? anchorRoomIDs.first : nil
        }()

        let allGroups = AgentWorkflowRoomGroup.buildGroups(
            instances: candidates,
            sessions: sessions,
            occupancy: occupancy,
            homeDirectory: homeDirectory,
            preferredRoomID: effectivePreferredRoomID,
            includeEmptySessions: false
        )
        let groupByAgentID: [AgentID: AgentWorkflowRoomGroup] = Dictionary(
            uniqueKeysWithValues: allGroups.flatMap { group in
                group.instances.map { ($0.agentID, group) }
            }
        )

        let availablePluginIDs = Array(Set(candidates.map(\.pluginID))).sorted()
        let trimmedSearch = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        func matchesFilters(_ instance: AgentWorkflowInstance) -> Bool {
            if let selectedPluginID, instance.pluginID != selectedPluginID {
                return false
            }
            guard !trimmedSearch.isEmpty else { return true }
            let occupiedName = occupancy.occupyingRun(for: instance)?.name ?? ""
            let roomName = groupByAgentID[instance.agentID]?.name ?? AgentWorkflowRoomGroup.roomName(fromDisplayName: instance.displayName)
            let statusTerm = occupancy.occupyingRun(for: instance) != nil
                ? "In use"
                : (instance.readiness == .ready && !occupancy.isKnown ? "Status unverified" : instance.readiness.shortTitle)
            let hostName = hostNamesByHostID[instance.hostID] ?? ""
            return [
                instance.displayName,
                roomName,
                hostName,
                instance.workingDirectory,
                instance.paneID,
                instance.pluginID,
                statusTerm,
                occupiedName,
            ].contains { $0.localizedCaseInsensitiveContains(trimmedSearch) }
        }

        let filtered = candidates.filter(matchesFilters)
        let baselineDefinition = savedDefinition ?? definition
        let roleName = definition.agents.first { $0.id == roleID }?.name
        let preferredPluginID = baselineDefinition.instance(for: roleID, in: uniqueInstances)?.pluginID
            ?? baselineDefinition.launchSpec(for: roleID)?.pluginID
            ?? definition.instance(for: roleID, in: uniqueInstances)?.pluginID
            ?? definition.launchSpec(for: roleID)?.pluginID
        let savedRoleAgentID = baselineDefinition.agentTargets?[roleID]?.agentID
            ?? baselineDefinition.instance(for: roleID, in: uniqueInstances)?.agentID
        let sameWorkflowRuns = AgentWorkflowRecentRun.matching(
            recentRuns,
            definitionID: definition.id,
            anchorAgentIDs: anchorAgentIDs
        )
        let otherWorkflowRuns = AgentWorkflowRecentRun.matchingOtherWorkflows(
            recentRuns,
            excludingDefinitionID: definition.id,
            anchorAgentIDs: anchorAgentIDs
        )

        func isSelectableInPrimaryList(_ instance: AgentWorkflowInstance) -> Bool {
            occupancy.occupyingRun(for: instance) == nil
                && instance.capabilityIssue == nil
                && instance.readiness == .ready
        }

        let primaryPool = filtered.filter(isSelectableInPrimaryList)
        let unavailablePool = filtered.filter { !isSelectableInPrimaryList($0) }

        var priorityByAgentID: [AgentID: AgentWorkflowCandidatePriority] = [:]
        var reasonsByAgentID: [AgentID: RecommendationReason] = [:]
        for instance in filtered {
            let inSameSession = !anchorSessionRefs.isEmpty
                && anchorSessionRefs.contains(AgentWorkflowSessionReference(instance.workspacePane))
            let evaluated = AgentWorkflowCandidatePriority.evaluate(
                instance: instance,
                roleID: roleID,
                roleName: roleName,
                anchorDisplayNames: anchorDisplayNames,
                explicitSelectedAgentID: explicitSelectedAgentID,
                inSameSession: inSameSession,
                preferredPluginID: preferredPluginID,
                savedRoleAgentID: savedRoleAgentID,
                sameWorkflowRuns: sameWorkflowRuns,
                otherWorkflowRuns: otherWorkflowRuns,
                useRecentPartnerRanking: occupancy.isKnown && !anchorAgentIDs.isEmpty
            )
            priorityByAgentID[instance.agentID] = evaluated.priority
            if occupancy.isKnown, let reason = evaluated.reason {
                reasonsByAgentID[instance.agentID] = reason
            }
        }

        func priority(for instance: AgentWorkflowInstance) -> AgentWorkflowCandidatePriority {
            priorityByAgentID[instance.agentID] ?? AgentWorkflowCandidatePriority(
                tier: .otherEligible,
                recentRunRank: .max,
                affinity: .zero,
                otherWorkflowRunRank: .max,
                isSavedBinding: false,
                inSameSession: false,
                matchesPreferredEngine: false,
                naturalDisplayName: AgentWorkflowRoomGroup.tabName(fromDisplayName: instance.displayName),
                agentIDKey: "\(instance.agentID.hostID.uuidString):\(instance.agentID.paneID.uuidString)"
            )
        }

        let recommended: [AgentWorkflowInstance]
        if occupancy.isKnown {
            recommended = primaryPool
                .filter { instance in
                    guard AgentWorkflowRoomGroup.isVerifiedReadyAndFree(instance, occupancy: occupancy) else {
                        return false
                    }
                    return reasonsByAgentID[instance.agentID] != nil
                }
                .sorted { priority(for: $0) < priority(for: $1) }
        } else {
            recommended = []
        }

        let recommendedAgentIDs = Set(recommended.map(\.agentID))
        let remaining = primaryPool.filter { !recommendedAgentIDs.contains($0.agentID) }

        func instanceRank(_ instance: AgentWorkflowInstance) -> Int {
            if occupancy.occupyingRun(for: instance) != nil {
                return 3
            }
            if instance.capabilityIssue != nil || instance.readiness == .unavailable {
                return 2
            }
            return instance.readiness == .ready ? 0 : 1
        }

        var remainingByGroupID: [String: [AgentWorkflowInstance]] = [:]
        for instance in remaining {
            let groupID = groupByAgentID[instance.agentID]?.id ?? "fallback:\(AgentWorkflowRoomGroup.roomName(fromDisplayName: instance.displayName))"
            remainingByGroupID[groupID, default: []].append(instance)
        }

        var rankedSections: [(section: RoomSection, isPreferred: Bool, bestPriority: AgentWorkflowCandidatePriority)] = []
        for group in allGroups {
            guard let items = remainingByGroupID[group.id], !items.isEmpty else { continue }
            let sortedItems = items.sorted { lhs, rhs in
                let leftRank = instanceRank(lhs)
                let rightRank = instanceRank(rhs)
                if leftRank != rightRank {
                    return leftRank < rightRank
                }
                return priority(for: lhs) < priority(for: rhs)
            }
            let bestPriority = priority(for: sortedItems[0])
            let availCount = sortedItems.count { isSelectableInPrimaryList($0) }
            rankedSections.append((
                section: RoomSection(
                    id: group.id,
                    roomName: group.name,
                    displayDirectory: AgentWorkflowRoomGroup.shortenedDisplayPath(group.directory, homeDirectory: homeDirectory),
                    instances: sortedItems,
                    availableCount: availCount
                ),
                isPreferred: effectivePreferredRoomID != nil && group.id == effectivePreferredRoomID,
                bestPriority: bestPriority
            ))
        }

        rankedSections.sort { lhs, rhs in
            if lhs.isPreferred != rhs.isPreferred {
                return lhs.isPreferred
            }
            if lhs.bestPriority.semanticPriority != rhs.bestPriority.semanticPriority {
                return lhs.bestPriority.semanticPriority < rhs.bestPriority.semanticPriority
            }
            if (lhs.section.availableCount > 0) != (rhs.section.availableCount > 0) {
                return lhs.section.availableCount > 0
            }
            let nameOrder = lhs.section.roomName.localizedStandardCompare(rhs.section.roomName)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.bestPriority < rhs.bestPriority
        }

        let sortedUnavailable = unavailablePool.sorted { lhs, rhs in
            let leftRank = instanceRank(lhs)
            let rightRank = instanceRank(rhs)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return priority(for: lhs) < priority(for: rhs)
        }

        let lockedDisplayByHost: [UUID: String] = Dictionary(uniqueKeysWithValues: refDirsByHost.map { hostID, entry in
            let hostHome = homeDirectoriesByHostID[hostID] ?? (hostID == definition.hostID ? homeDirectory : nil)
            let display = AgentWorkflowRoomGroup.shortenedDisplayPath(entry.raw ?? entry.normalized, homeDirectory: hostHome) ?? entry.normalized
            return (hostID, display)
        })

        return Self(
            referenceDirectory: referenceDir?.normalized,
            referenceDisplayDirectory: AgentWorkflowRoomGroup.shortenedDisplayPath(referenceDir?.raw ?? referenceDir?.normalized, homeDirectory: homeDirectory),
            lockedDirectoryByHostID: lockedDisplayByHost,
            excludedByDirectoryCount: excludedByDir,
            availablePluginIDs: availablePluginIDs,
            recommended: recommended,
            roomSections: rankedSections.map(\.section),
            unavailableOrOccupied: sortedUnavailable,
            reasonsByAgentID: reasonsByAgentID,
            totalCandidateCount: candidates.count,
            occupancyKnown: occupancy.isKnown
        )
    }
}

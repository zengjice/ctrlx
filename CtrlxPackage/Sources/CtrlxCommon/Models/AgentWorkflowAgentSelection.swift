import CtrlxNetworking
import Foundation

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

    /// Computes a deterministic Room Quick-Fill plan.
    /// Pauses and returns `.occupancyUnknown` when occupancy is not verified.
    public static func plan(
        for definition: AgentWorkflowDefinition,
        originalDefinition: AgentWorkflowDefinition? = nil,
        room: AgentWorkflowRoomGroup,
        instances: [AgentWorkflowInstance],
        occupancy: AgentWorkflowOccupancy,
        homeDirectory: String?
    ) -> MatchResult {
        guard occupancy.isKnown else { return .occupancyUnknown }

        let baseline = originalDefinition ?? definition
        let roles = activeRoles(in: definition)
        let uniqueInstances = AgentWorkflowRoomGroup.deduplicated(instances)
        let eligibleInRoom = room.instances.compactMap { roomInstance -> AgentWorkflowInstance? in
            guard let live = uniqueInstances.first(where: { $0.agentID == roomInstance.agentID }) else { return nil }
            return AgentWorkflowRoomGroup.isVerifiedReadyAndFree(live, occupancy: occupancy) ? live : nil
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

        func matchesRoomDirectory(_ instance: AgentWorkflowInstance) -> Bool {
            guard let roomNorm = room.normalizedDirectory else { return false }
            let norm = AgentWorkflowDirectoryPath.normalize(instance.workingDirectory, homeDirectory: homeDirectory)
            return !norm.isEmpty && norm == roomNorm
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

        // Pass 1: honor each role's preferred engine first so an earlier role
        // with a different engine cannot steal an exact engine match.
        for role in roles {
            guard let preferred = preferredPlugin(for: role.id) else { continue }
            let candidates = eligibleInRoom.filter { !usedAgentIDs.contains($0.agentID) && $0.pluginID == preferred }
            if let chosen = candidates.first(where: matchesRoomDirectory) ?? candidates.first {
                usedAgentIDs.insert(chosen.agentID)
                assigned[role.id] = chosen.target
            }
        }

        // Pass 2: fill remaining roles with any distinct ready & free agent in the room.
        var unfilled: [UUID] = []
        for role in roles where assigned[role.id] == nil {
            let candidates = eligibleInRoom.filter { !usedAgentIDs.contains($0.agentID) }
            if let chosen = candidates.first(where: matchesRoomDirectory) ?? candidates.first {
                usedAgentIDs.insert(chosen.agentID)
                assigned[role.id] = chosen.target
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
        engines: [AgentWorkflowLaunchCatalog.Engine]
    ) -> AgentWorkflowAgentLaunchSpec? {
        let availableEngines = engines.filter { $0.unavailableReason == nil }
        guard !availableEngines.isEmpty else { return nil }

        let destination: AgentWorkflowAgentLaunchSpec.Destination = room.sessionReference != nil ? .existingRoom : .newRoom
        let roomDir = room.directory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitDir = roomDir?.isEmpty == false ? roomDir : nil

        // 1. Reuse existing valid auto-create launchSpec on this role if its engine & provider are still available.
        if
            let existingSpec = originalDefinition.launchSpec(for: roleID),
            let engine = availableEngines.first(where: { $0.id == existingSpec.pluginID }) {
            let providerValid: Bool = if let providerID = existingSpec.providerID {
                engine.providers.isEmpty || engine.providers.contains(where: { $0.id == providerID })
            } else {
                true
            }
            if providerValid {
                let candidate = AgentWorkflowAgentLaunchSpec(
                    pluginID: engine.id,
                    providerID: existingSpec.providerID,
                    modelSelection: existingSpec.modelSelection,
                    destination: destination,
                    session: destination == .existingRoom ? room.sessionReference : nil,
                    workingDirectory: explicitDir,
                    roomName: destination == .newRoom ? room.name : nil
                )
                if (try? candidate.validate(fallbackWorkingDirectory: originalDefinition.normalizedWorkingDirectoryInput)) != nil {
                    return candidate
                }
            }
        }

        // 2. Otherwise prefer the role's original engine (with Host default account/provider).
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
            providerID: engine.defaultProviderID,
            modelSelection: nil,
            destination: destination,
            session: destination == .existingRoom ? room.sessionReference : nil,
            workingDirectory: explicitDir,
            roomName: destination == .newRoom ? room.name : nil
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
                    engines: engines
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
        public let matchedPeerRoleIDs: [UUID]
        public let unfilledRoleIDs: [UUID]
        public let clearedConflictingRoleIDs: [UUID]
        public let blockedByInactiveRoleConflict: Bool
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
    /// from that Agent:
    /// - Preserves existing auto-create (`agentLaunchSpecs`) on remaining active roles.
    /// - For remaining non-auto-create active roles, matches idle ready peers in the
    ///   current Agent's Room when occupancy is verified (preserving an already-matching
    ///   saved peer in that Room, then preferring preferred engine + same directory).
    /// - When no Room peer matches (or occupancy is unknown), keeps any non-colliding
    ///   saved binding and clears only colliding or missing roles into `unfilledRoleIDs`.
    /// - Refuses to introduce duplicate bindings when an inactive role already owns `target`.
    public static func prebindForAgent(
        definition: AgentWorkflowDefinition,
        target: AgentWorkflowTarget,
        instances: [AgentWorkflowInstance],
        occupancy: AgentWorkflowOccupancy,
        sessions: [AgentWorkflowLaunchCatalog.Session] = [],
        homeDirectory: String? = nil
    ) -> PrebindResult {
        let roles = activeRoles(in: definition)
        guard let entryID = entryRoleID(in: definition) else {
            return PrebindResult(
                definition: definition,
                entryRoleID: nil,
                matchedRoom: nil,
                matchedPeerRoleIDs: [],
                unfilledRoleIDs: [],
                clearedConflictingRoleIDs: [],
                blockedByInactiveRoleConflict: false
            )
        }

        let uniqueInstances = AgentWorkflowRoomGroup.deduplicated(instances)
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

        let currentInstance = uniqueInstances.first { $0.agentID == target.agentID }
        let currentRoom: AgentWorkflowRoomGroup?
        if let currentInstance {
            let groups = AgentWorkflowRoomGroup.buildGroups(
                instances: uniqueInstances,
                sessions: sessions,
                occupancy: occupancy,
                homeDirectory: homeDirectory,
                includeEmptySessions: false
            )
            currentRoom = groups.first { group in
                group.instances.contains { $0.agentID == currentInstance.agentID }
            }
        } else {
            currentRoom = nil
        }

        let preferredDirectoryNorm: String? = {
            if let dir = currentInstance?.workingDirectory {
                let norm = AgentWorkflowDirectoryPath.normalize(dir, homeDirectory: homeDirectory)
                if !norm.isEmpty {
                    return norm
                }
            }
            return currentRoom?.normalizedDirectory
        }()

        func matchesPreferredDirectory(_ instance: AgentWorkflowInstance) -> Bool {
            guard let preferredDirectoryNorm else { return false }
            let norm = AgentWorkflowDirectoryPath.normalize(instance.workingDirectory, homeDirectory: homeDirectory)
            return !norm.isEmpty && norm == preferredDirectoryNorm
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

        // Remaining active roles that do not already use Auto-create (`launchSpec`).
        let peerRoles = roles.filter { $0.id != entryID && definition.launchSpec(for: $0.id) == nil }

        let eligiblePeersInRoom: [AgentWorkflowInstance] = if occupancy.isKnown, let currentRoom {
            currentRoom.instances.compactMap { roomInstance in
                guard let live = uniqueInstances.first(where: { $0.agentID == roomInstance.agentID }) else { return nil }
                guard !usedAgentIDs.contains(live.agentID) else { return nil }
                return AgentWorkflowRoomGroup.isVerifiedReadyAndFree(live, occupancy: occupancy) ? live : nil
            }
        } else {
            []
        }

        var assigned: [UUID: AgentWorkflowTarget] = [:]
        var newlyMatchedPeers: [UUID] = []

        // Pass 0: keep any peer role whose saved binding is already ready & free in this Room.
        for role in peerRoles {
            guard
                let saved = savedTarget(for: role.id),
                !usedAgentIDs.contains(saved.agentID),
                eligiblePeersInRoom.contains(where: { $0.agentID == saved.agentID }) else { continue }
            updated.bind(saved, to: role.id)
            usedAgentIDs.insert(saved.agentID)
            assigned[role.id] = saved
        }

        // Pass 1: honor each remaining peer role's original engine in this Room.
        for role in peerRoles where assigned[role.id] == nil {
            guard let preferred = preferredPlugin(for: role.id) else { continue }
            let candidates = eligiblePeersInRoom.filter { !usedAgentIDs.contains($0.agentID) && $0.pluginID == preferred }
            if let chosen = candidates.first(where: matchesPreferredDirectory) ?? candidates.first {
                updated.bind(chosen.target, to: role.id)
                usedAgentIDs.insert(chosen.agentID)
                assigned[role.id] = chosen.target
                newlyMatchedPeers.append(role.id)
            }
        }

        // Pass 2: fill any remaining peer role with any ready & free Agent in this Room.
        for role in peerRoles where assigned[role.id] == nil {
            let candidates = eligiblePeersInRoom.filter { !usedAgentIDs.contains($0.agentID) }
            if let chosen = candidates.first(where: matchesPreferredDirectory) ?? candidates.first {
                updated.bind(chosen.target, to: role.id)
                usedAgentIDs.insert(chosen.agentID)
                assigned[role.id] = chosen.target
                newlyMatchedPeers.append(role.id)
            }
        }

        // Pass 3: keep non-colliding saved bindings; clear only colliding or missing roles.
        var unfilled: [UUID] = []
        var clearedConflicting: [UUID] = []
        for role in peerRoles where assigned[role.id] == nil {
            if let saved = savedTarget(for: role.id) {
                if !usedAgentIDs.contains(saved.agentID) {
                    updated.bind(saved, to: role.id)
                    usedAgentIDs.insert(saved.agentID)
                } else {
                    clearAssignment(for: role.id, in: &updated)
                    unfilled.append(role.id)
                    clearedConflicting.append(role.id)
                }
            } else {
                clearAssignment(for: role.id, in: &updated)
                unfilled.append(role.id)
            }
        }

        if !unfilled.isEmpty, updated.usesRoles != true {
            // Materialize any untouched legacy role bindings (e.g. inactive roles)
            // before disabling legacy instance-ID fallback so cleared roles stay
            // unassigned across rendering, directory checks, and repeated swaps.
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
            matchedPeerRoleIDs: newlyMatchedPeers,
            unfilledRoleIDs: unfilled,
            clearedConflictingRoleIDs: clearedConflicting,
            blockedByInactiveRoleConflict: false
        )
    }

    /// Finds a single-click same-directory ready & free Agent suggestion when `roleID`
    /// deviates from the workflow target or peer roles' directory.
    /// Returns `nil` when occupancy is unknown, when `roleID` already matches an explicit
    /// workflow target directory, or when the only candidate is `roleID`'s own current Agent.
    public static func sameDirectorySuggestion(
        for roleID: UUID,
        definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        occupancy: AgentWorkflowOccupancy,
        sessionDirectories: [AgentWorkflowSessionReference: String] = [:],
        homeDirectory: String?
    ) -> AgentWorkflowInstance? {
        guard occupancy.isKnown else { return nil }
        let uniqueInstances = AgentWorkflowRoomGroup.deduplicated(instances)
        let check = AgentWorkflowDirectoryCheck.evaluate(
            definition: definition,
            instances: uniqueInstances,
            sessionDirectories: sessionDirectories,
            homeDirectory: homeDirectory
        )
        guard let thisRole = check.roles.first(where: { $0.roleID == roleID }) else { return nil }

        let targetDir: String?
        if let workflowTarget = check.normalizedTargetDirectory {
            guard thisRole.differsFromTarget else { return nil }
            targetDir = workflowTarget
        } else {
            guard thisRole.differsFromPeers else { return nil }
            let otherDirs = Set(check.roles.filter { $0.roleID != roleID }.compactMap(\.normalizedDirectory))
            targetDir = otherDirs.count == 1 ? otherDirs.first : nil
        }
        guard let targetDir, !targetDir.isEmpty else { return nil }

        let excludedAgentIDs = Set(
            definition.agents.compactMap { role -> AgentID? in
                definition.agentTargets?[role.id]?.agentID
                    ?? definition.instance(for: role.id, in: uniqueInstances)?.agentID
            }
        )
        let currentPluginID = definition.instance(for: roleID, in: uniqueInstances)?.pluginID
            ?? definition.launchSpec(for: roleID)?.pluginID

        let matching = uniqueInstances.filter { instance in
            !excludedAgentIDs.contains(instance.agentID)
                && AgentWorkflowRoomGroup.isVerifiedReadyAndFree(instance, occupancy: occupancy)
                && AgentWorkflowDirectoryPath.normalize(instance.workingDirectory, homeDirectory: homeDirectory) == targetDir
        }
        if let currentPluginID, let samePlugin = matching.first(where: { $0.pluginID == currentPluginID }) {
            return samePlugin
        }
        return matching.first
    }
}

/// Pure ranking, filtering, and Room-grouping model shared by Mac Popover and iOS Sheet Agent pickers.
public struct AgentWorkflowAgentPickerModel: Equatable, Sendable {
    public struct RoomSection: Equatable, Identifiable, Sendable {
        public let id: String
        public let roomName: String
        public let displayDirectory: String?
        public let instances: [AgentWorkflowInstance]
        public let availableCount: Int
    }

    public let referenceDirectory: String?
    public let referenceDisplayDirectory: String?
    public let availablePluginIDs: [String]
    public let recommended: [AgentWorkflowInstance]
    public let roomSections: [RoomSection]
    public let unavailableOrOccupied: [AgentWorkflowInstance]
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
        preferredRoomID: String? = nil,
        searchQuery: String = "",
        availableOnly: Bool = true,
        sameDirectoryOnly: Bool = false,
        selectedPluginID: String? = nil
    ) -> Self {
        let uniqueInstances = AgentWorkflowRoomGroup.deduplicated(instances)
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
        let candidates = uniqueInstances.filter { !otherAgentIDs.contains($0.agentID) }

        let allGroups = AgentWorkflowRoomGroup.buildGroups(
            instances: candidates,
            sessions: sessions,
            occupancy: occupancy,
            homeDirectory: homeDirectory,
            preferredRoomID: preferredRoomID,
            includeEmptySessions: false
        )
        let groupByAgentID: [AgentID: AgentWorkflowRoomGroup] = Dictionary(
            uniqueKeysWithValues: allGroups.flatMap { group in
                group.instances.map { ($0.agentID, group) }
            }
        )

        // Derive reference directory: workflow target > unambiguous peer role directory > preferred room directory.
        let directoryCheck = AgentWorkflowDirectoryCheck.evaluate(
            definition: definition,
            instances: uniqueInstances,
            sessionDirectories: sessionDirectories,
            homeDirectory: homeDirectory
        )
        let referenceDir: (normalized: String, raw: String?)? = {
            if let norm = directoryCheck.normalizedTargetDirectory, !norm.isEmpty {
                return (norm, directoryCheck.targetDirectory)
            }
            let otherResolved = directoryCheck.roles.filter { $0.roleID != roleID && $0.normalizedDirectory != nil }
            let distinctOther = Set(otherResolved.compactMap(\.normalizedDirectory))
            if distinctOther.count == 1, let norm = distinctOther.first {
                let raw = otherResolved.first(where: { $0.normalizedDirectory == norm })?.rawDirectory
                return (norm, raw)
            }
            if
                let preferredRoomID,
                let preferred = allGroups.first(where: { $0.id == preferredRoomID }),
                let norm = preferred.normalizedDirectory {
                return (norm, preferred.directory)
            }
            return nil
        }()

        let availablePluginIDs = Array(Set(candidates.map(\.pluginID))).sorted()
        let trimmedSearch = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        func matchesFilters(_ instance: AgentWorkflowInstance) -> Bool {
            if let selectedPluginID, instance.pluginID != selectedPluginID {
                return false
            }
            if sameDirectoryOnly, let refNorm = referenceDir?.normalized {
                let norm = AgentWorkflowDirectoryPath.normalize(instance.workingDirectory, homeDirectory: homeDirectory)
                if norm != refNorm {
                    return false
                }
            }
            guard !trimmedSearch.isEmpty else { return true }
            let occupiedName = occupancy.occupyingRun(for: instance)?.name ?? ""
            let roomName = groupByAgentID[instance.agentID]?.name ?? AgentWorkflowRoomGroup.roomName(fromDisplayName: instance.displayName)
            let statusTerm = occupancy.occupyingRun(for: instance) != nil
                ? "In use"
                : (instance.readiness == .ready && !occupancy.isKnown ? "Status unverified" : instance.readiness.shortTitle)
            return [
                instance.displayName,
                roomName,
                instance.workingDirectory,
                instance.paneID,
                instance.pluginID,
                statusTerm,
                occupiedName,
            ].contains { $0.localizedCaseInsensitiveContains(trimmedSearch) }
        }

        let filtered = candidates.filter(matchesFilters)
        let preferredPluginID = definition.instance(for: roleID, in: uniqueInstances)?.pluginID
            ?? definition.launchSpec(for: roleID)?.pluginID

        func isSelectableInPrimaryList(_ instance: AgentWorkflowInstance) -> Bool {
            occupancy.occupyingRun(for: instance) == nil
                && instance.capabilityIssue == nil
                && instance.readiness == .ready
        }

        let primaryPool = filtered.filter(isSelectableInPrimaryList)
        let unavailablePool = filtered.filter { !isSelectableInPrimaryList($0) }

        // Automatic recommendations require verified occupancy AND a known reference directory.
        let recommended: [AgentWorkflowInstance]
        if occupancy.isKnown, let refNorm = referenceDir?.normalized {
            recommended = primaryPool
                .enumerated()
                .filter { _, instance in
                    AgentWorkflowRoomGroup.isVerifiedReadyAndFree(instance, occupancy: occupancy)
                        && AgentWorkflowDirectoryPath.normalize(instance.workingDirectory, homeDirectory: homeDirectory) == refNorm
                }
                .sorted { lhs, rhs in
                    let leftInPreferredRoom = groupByAgentID[lhs.element.agentID]?.id == preferredRoomID
                    let rightInPreferredRoom = groupByAgentID[rhs.element.agentID]?.id == preferredRoomID
                    if leftInPreferredRoom != rightInPreferredRoom {
                        return leftInPreferredRoom
                    }
                    let leftSamePlugin = preferredPluginID != nil && lhs.element.pluginID == preferredPluginID
                    let rightSamePlugin = preferredPluginID != nil && rhs.element.pluginID == preferredPluginID
                    if leftSamePlugin != rightSamePlugin {
                        return leftSamePlugin
                    }
                    return lhs.offset < rhs.offset
                }
                .map(\.element)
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

        var roomSections: [RoomSection] = []
        for group in allGroups {
            guard let items = remainingByGroupID[group.id], !items.isEmpty else { continue }
            let sortedItems = items.enumerated().sorted { lhs, rhs in
                let leftRank = instanceRank(lhs.element)
                let rightRank = instanceRank(rhs.element)
                if leftRank != rightRank {
                    return leftRank < rightRank
                }
                return lhs.offset < rhs.offset
            }.map(\.element)
            let availCount = sortedItems.count { isSelectableInPrimaryList($0) }
            roomSections.append(RoomSection(
                id: group.id,
                roomName: group.name,
                displayDirectory: AgentWorkflowRoomGroup.shortenedDisplayPath(group.directory, homeDirectory: homeDirectory),
                instances: sortedItems,
                availableCount: availCount
            ))
        }

        let sortedUnavailable = unavailablePool.enumerated().sorted { lhs, rhs in
            let leftRank = instanceRank(lhs.element)
            let rightRank = instanceRank(rhs.element)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        return Self(
            referenceDirectory: referenceDir?.normalized,
            referenceDisplayDirectory: AgentWorkflowRoomGroup.shortenedDisplayPath(referenceDir?.raw ?? referenceDir?.normalized, homeDirectory: homeDirectory),
            availablePluginIDs: availablePluginIDs,
            recommended: recommended,
            roomSections: roomSections,
            unavailableOrOccupied: sortedUnavailable,
            totalCandidateCount: candidates.count,
            occupancyKnown: occupancy.isKnown
        )
    }
}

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
        engines: [AgentWorkflowLaunchCatalog.Engine],
        targetHostID: UUID? = nil,
        coordinatorHostID: UUID? = nil
    ) -> AgentWorkflowAgentLaunchSpec? {
        let availableEngines = engines.filter { $0.unavailableReason == nil }
        guard !availableEngines.isEmpty else { return nil }

        let effectiveCoordinatorHostID = coordinatorHostID ?? originalDefinition.hostID
        let isRemoteTarget = (targetHostID != nil && targetHostID != effectiveCoordinatorHostID)
        let resolvedSpecHostID: UUID? = isRemoteTarget ? targetHostID : nil
        let resolvedTargetHostID = targetHostID ?? effectiveCoordinatorHostID

        let destination: AgentWorkflowAgentLaunchSpec.Destination = room.sessionReference != nil ? .existingRoom : .newRoom
        let roomDir = room.directory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitDir = roomDir?.isEmpty == false ? roomDir : nil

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
                    coordinatorHostID: coordinatorHostID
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
    /// from that Agent:
    /// - Preserves existing auto-create (`agentLaunchSpecs`) on remaining active roles.
    /// - For remaining non-auto-create active roles when occupancy is verified:
    ///   1. Prioritizes ready & free recent partners from earlier runs of the same workflow
    ///      (exact `roleID` match first, then co-runner fallback for swapped/2-role runs;
    ///      works across Rooms/directories and walks back to older runs if latest is busy).
    ///   2. Then matches idle ready peers in the current Agent's Room (preserving an
    ///      already-matching saved peer in that Room, then preferred engine + same directory).
    ///   3. Otherwise keeps any non-colliding saved binding and clears only colliding or
    ///      missing roles into `unfilledRoleIDs`.
    /// - Refuses to introduce duplicate bindings when an inactive role already owns `target`.
    public static func prebindForAgent(
        definition: AgentWorkflowDefinition,
        target: AgentWorkflowTarget,
        instances: [AgentWorkflowInstance],
        occupancy: AgentWorkflowOccupancy,
        sessions: [AgentWorkflowLaunchCatalog.Session] = [],
        homeDirectory: String? = nil,
        recentRuns: [AgentWorkflowRecentRun] = []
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

        let preferredDirectoryNorm = AgentWorkflowCandidatePriority.referenceDirectory(
            definition: definition,
            instances: uniqueInstances,
            pinnedAnchorAgentID: target.agentID,
            preferredRoom: currentRoom,
            homeDirectory: homeDirectory
        )?.normalized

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
        let currentRoomAgentIDs = Set(currentRoom?.instances.map(\.agentID) ?? [])

        var assigned: [UUID: AgentWorkflowTarget] = [:]
        var matchedRecentPartners: [UUID] = []
        var newlyMatchedPeers: [UUID] = []

        // Tiers 0...4 (recent partners + same-Room matches) use the exact same
        // `AgentWorkflowCandidatePriority.evaluate` scoring as the Change Agent Picker.
        // Selecting the globally highest-priority `(role, candidate)` pair at each step
        // ensures newer runs always win exact-role partners before older runs can steal them.
        if occupancy.isKnown, !peerRoles.isEmpty {
            let matchingRuns = AgentWorkflowRecentRun.matching(
                recentRuns,
                definitionID: definition.id,
                anchorAgentIDs: [target.agentID]
            )
            let readyFreeCandidates = uniqueInstances.enumerated().filter { _, instance in
                !usedAgentIDs.contains(instance.agentID)
                    && AgentWorkflowRoomGroup.isVerifiedReadyAndFree(instance, occupancy: occupancy)
            }
            struct ScoredCandidate {
                let roleIndex: Int
                let roleID: UUID
                let instance: AgentWorkflowInstance
                let priority: AgentWorkflowCandidatePriority
            }
            var scored: [ScoredCandidate] = []
            scored.reserveCapacity(peerRoles.count * readyFreeCandidates.count)
            for (roleIndex, role) in peerRoles.enumerated() {
                let preferredEngine = preferredPlugin(for: role.id)
                let savedID = savedTarget(for: role.id)?.agentID
                for (offset, candidate) in readyFreeCandidates {
                    let evaluated = AgentWorkflowCandidatePriority.evaluate(
                        instance: candidate,
                        stableOrder: offset,
                        roleID: role.id,
                        inPreferredRoom: currentRoomAgentIDs.contains(candidate.agentID),
                        matchesPreferredDirectory: matchesPreferredDirectory(candidate),
                        preferredPluginID: preferredEngine,
                        savedRoleAgentID: savedID,
                        recentRuns: matchingRuns,
                        useRecentPartnerRanking: true
                    )
                    guard evaluated.priority.tier <= .sameRoom else { continue }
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
            for item in scored {
                guard assigned[item.roleID] == nil, !usedAgentIDs.contains(item.instance.agentID) else { continue }
                updated.bind(item.instance.target, to: item.roleID)
                usedAgentIDs.insert(item.instance.agentID)
                assigned[item.roleID] = item.instance.target
                switch item.priority.tier {
                case .recentPartnerExactRole,
                     .recentPartnerCoRunner:
                    matchedRecentPartners.append(item.roleID)
                case .sameRoomSameEngine,
                     .sameRoom:
                    newlyMatchedPeers.append(item.roleID)
                case .savedBindingInRoom,
                     .savedBindingOtherRoom,
                     .sameDirectoryOtherRoom,
                     .otherAvailable:
                    break
                }
            }
        }

        // Pass 3 (Tier 5): keep non-colliding saved bindings; clear only colliding or missing roles.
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
            matchedRecentPartnerRoleIDs: matchedRecentPartners,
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

/// Unified 8-tier candidate ranking shared by automatic prebinding and the `Change Agent` picker:
/// 0. Recent same-workflow partner (exact `roleID`)
/// 1. Recent same-workflow co-runner (swapped role / 2-role summary)
/// 2. Saved binding in preferred Room
/// 3. Same Room + preferred engine
/// 4. Same Room (any engine)
/// 5. Saved binding in another Room
/// 6. Same working directory in another Room
/// 7. Other available candidates
public struct AgentWorkflowCandidatePriority: Comparable, Equatable, Sendable {
    public enum Tier: Int, Comparable, Equatable, Sendable {
        case recentPartnerExactRole = 0
        case recentPartnerCoRunner = 1
        case savedBindingInRoom = 2
        case sameRoomSameEngine = 3
        case sameRoom = 4
        case savedBindingOtherRoom = 5
        case sameDirectoryOtherRoom = 6
        case otherAvailable = 7

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public let tier: Tier
    public let recentRunRank: Int
    public let matchesPreferredEngine: Bool
    public let matchesPreferredDirectory: Bool
    public let inPreferredRoom: Bool
    public let isSavedBinding: Bool
    public let stableOrder: Int

    /// Semantic ranking without input-order tie-breaking, so equal-priority Room sections
    /// fall through cleanly to availability and alphabetical `roomName` ordering.
    public var semanticPriority: Self {
        Self(
            tier: tier,
            recentRunRank: recentRunRank,
            matchesPreferredEngine: matchesPreferredEngine,
            matchesPreferredDirectory: matchesPreferredDirectory,
            inPreferredRoom: inPreferredRoom,
            isSavedBinding: isSavedBinding,
            stableOrder: 0
        )
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.tier != rhs.tier {
            return lhs.tier < rhs.tier
        }
        if lhs.recentRunRank != rhs.recentRunRank {
            return lhs.recentRunRank < rhs.recentRunRank
        }
        if lhs.matchesPreferredEngine != rhs.matchesPreferredEngine {
            return lhs.matchesPreferredEngine
        }
        if lhs.matchesPreferredDirectory != rhs.matchesPreferredDirectory {
            return lhs.matchesPreferredDirectory
        }
        if lhs.inPreferredRoom != rhs.inPreferredRoom {
            return lhs.inPreferredRoom
        }
        if lhs.isSavedBinding != rhs.isSavedBinding {
            return lhs.isSavedBinding
        }
        return lhs.stableOrder < rhs.stableOrder
    }

    /// Resolves the shared reference directory used for candidate priority ranking across
    /// both automatic prebinding and the Change Agent picker:
    /// explicit workflow target directory > pinned anchor Agent directory > unambiguous peer roles > preferred Room.
    public static func referenceDirectory(
        definition: AgentWorkflowDefinition,
        instances: [AgentWorkflowInstance],
        directoryCheck: AgentWorkflowDirectoryCheck? = nil,
        pinnedAnchorAgentID: AgentID? = nil,
        excludingRoleID: UUID? = nil,
        preferredRoom: AgentWorkflowRoomGroup? = nil,
        homeDirectory: String? = nil
    ) -> (normalized: String, raw: String?)? {
        if let targetNorm = directoryCheck?.normalizedTargetDirectory, !targetNorm.isEmpty {
            return (targetNorm, directoryCheck?.targetDirectory)
        }
        if let rawTarget = definition.normalizedWorkingDirectoryInput {
            let norm = AgentWorkflowDirectoryPath.normalize(rawTarget, homeDirectory: homeDirectory)
            if !norm.isEmpty {
                return (norm, rawTarget)
            }
        }
        if
            let pinnedAnchorAgentID,
            let pinned = instances.first(where: { $0.agentID == pinnedAnchorAgentID }) {
            let norm = AgentWorkflowDirectoryPath.normalize(pinned.workingDirectory, homeDirectory: homeDirectory)
            if !norm.isEmpty {
                return (norm, pinned.workingDirectory)
            }
        }
        if let directoryCheck, let excludingRoleID {
            let otherResolved = directoryCheck.roles.filter { $0.roleID != excludingRoleID && $0.normalizedDirectory != nil }
            let distinctOther = Set(otherResolved.compactMap(\.normalizedDirectory))
            if distinctOther.count == 1, let norm = distinctOther.first {
                let raw = otherResolved.first(where: { $0.normalizedDirectory == norm })?.rawDirectory
                return (norm, raw)
            }
        }
        if let preferredRoom, let norm = preferredRoom.normalizedDirectory, !norm.isEmpty {
            return (norm, preferredRoom.directory)
        }
        return nil
    }

    public static func evaluate(
        instance: AgentWorkflowInstance,
        stableOrder: Int,
        roleID: UUID,
        inPreferredRoom: Bool,
        matchesPreferredDirectory: Bool,
        preferredPluginID: String?,
        savedRoleAgentID: AgentID?,
        recentRuns: [AgentWorkflowRecentRun],
        useRecentPartnerRanking: Bool
    ) -> (priority: Self, reason: AgentWorkflowAgentPickerModel.RecommendationReason?) {
        let sameEngine = preferredPluginID != nil && instance.pluginID == preferredPluginID
        let isSaved = savedRoleAgentID == instance.agentID

        var exactRoleRunRank: Int?
        var coRunnerRunRank: Int?
        if useRecentPartnerRanking {
            for (index, run) in recentRuns.enumerated() {
                if exactRoleRunRank == nil, run.roleAgentIDs[roleID] == instance.agentID {
                    exactRoleRunRank = index
                }
                if coRunnerRunRank == nil, run.agentIDs.contains(instance.agentID) {
                    coRunnerRunRank = index
                }
            }
        }

        let tier: Tier
        let recentRank: Int
        let reason: AgentWorkflowAgentPickerModel.RecommendationReason?
        if let exactRoleRunRank {
            tier = .recentPartnerExactRole
            recentRank = exactRoleRunRank
            reason = .recentPartnerExactRole
        } else if let coRunnerRunRank {
            tier = .recentPartnerCoRunner
            recentRank = coRunnerRunRank
            reason = .recentPartner
        } else if isSaved && inPreferredRoom {
            tier = .savedBindingInRoom
            recentRank = .max
            reason = .savedInRoom
        } else if inPreferredRoom && sameEngine {
            tier = .sameRoomSameEngine
            recentRank = .max
            reason = .sameRoomSameEngine
        } else if inPreferredRoom {
            tier = .sameRoom
            recentRank = .max
            reason = .sameRoom
        } else if isSaved {
            tier = .savedBindingOtherRoom
            recentRank = .max
            reason = .savedBinding
        } else if matchesPreferredDirectory {
            tier = .sameDirectoryOtherRoom
            recentRank = .max
            reason = .sameDirectory
        } else {
            tier = .otherAvailable
            recentRank = .max
            reason = nil
        }

        return (
            Self(
                tier: tier,
                recentRunRank: recentRank,
                matchesPreferredEngine: sameEngine,
                matchesPreferredDirectory: matchesPreferredDirectory,
                inPreferredRoom: inPreferredRoom,
                isSavedBinding: isSaved,
                stableOrder: stableOrder
            ),
            reason
        )
    }
}

/// Pure ranking, filtering, and Room-grouping model shared by Mac Popover and iOS Sheet Agent pickers.
public struct AgentWorkflowAgentPickerModel: Equatable, Sendable {
    public enum RecommendationReason: Equatable, Sendable {
        case recentPartnerExactRole
        case recentPartner
        case savedInRoom
        case sameRoomSameEngine
        case sameRoom
        case savedBinding
        case sameDirectory

        public var badgeTitle: String {
            switch self {
            case .recentPartnerExactRole,
                 .recentPartner: "Recent partner"
            case .savedInRoom: "Saved · Same folder session"
            case .sameRoomSameEngine: "Same folder session · Same engine"
            case .sameRoom: "Same folder session"
            case .savedBinding: "Saved"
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
        preferredRoomID: String? = nil,
        savedDefinition: AgentWorkflowDefinition? = nil,
        historyAnchorAgentID: AgentID? = nil,
        recentRuns: [AgentWorkflowRecentRun] = [],
        searchQuery: String = "",
        availableOnly: Bool = true,
        sameDirectoryOnly: Bool = false,
        selectedPluginID: String? = nil,
        hostNamesByHostID: [UUID: String] = [:]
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

        // Build full Room lookup across all live instances so anchor roles (excluded from
        // `candidates`) still resolve their Room and directory accurately.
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

        let activeRoleIDs = definition.agentInstanceIDs
        let otherBoundActiveAgentIDs = Set(
            definition.agents
                .filter { $0.id != roleID && activeRoleIDs.contains($0.id) }
                .compactMap { other -> AgentID? in
                    definition.agentTargets?[other.id]?.agentID
                        ?? definition.instance(for: other.id, in: uniqueInstances)?.agentID
                }
        )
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

        let directoryCheck = AgentWorkflowDirectoryCheck.evaluate(
            definition: definition,
            instances: uniqueInstances,
            sessionDirectories: sessionDirectories,
            homeDirectory: homeDirectory
        )
        let preferredRoomGroup = effectivePreferredRoomID.flatMap { targetID in
            allInstanceGroups.first { $0.id == targetID }
        }
        let referenceDir = AgentWorkflowCandidatePriority.referenceDirectory(
            definition: definition,
            instances: uniqueInstances,
            directoryCheck: directoryCheck,
            pinnedAnchorAgentID: pinnedAnchorAgentID,
            excludingRoleID: roleID,
            preferredRoom: preferredRoomGroup,
            homeDirectory: homeDirectory
        )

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
        let preferredPluginID = baselineDefinition.instance(for: roleID, in: uniqueInstances)?.pluginID
            ?? baselineDefinition.launchSpec(for: roleID)?.pluginID
            ?? definition.instance(for: roleID, in: uniqueInstances)?.pluginID
            ?? definition.launchSpec(for: roleID)?.pluginID
        let savedRoleAgentID = baselineDefinition.agentTargets?[roleID]?.agentID
            ?? baselineDefinition.instance(for: roleID, in: uniqueInstances)?.agentID
        let relevantRecentRuns = AgentWorkflowRecentRun.matching(
            recentRuns,
            definitionID: definition.id,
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
        for (offset, instance) in filtered.enumerated() {
            let inPreferredRoom = effectivePreferredRoomID != nil && roomIDByAnyAgentID[instance.agentID] == effectivePreferredRoomID
            let matchesDir: Bool = if let refNorm = referenceDir?.normalized {
                AgentWorkflowDirectoryPath.normalize(instance.workingDirectory, homeDirectory: homeDirectory) == refNorm
            } else {
                false
            }
            let evaluated = AgentWorkflowCandidatePriority.evaluate(
                instance: instance,
                stableOrder: offset,
                roleID: roleID,
                inPreferredRoom: inPreferredRoom,
                matchesPreferredDirectory: matchesDir,
                preferredPluginID: preferredPluginID,
                savedRoleAgentID: savedRoleAgentID,
                recentRuns: relevantRecentRuns,
                useRecentPartnerRanking: occupancy.isKnown && !anchorAgentIDs.isEmpty
            )
            priorityByAgentID[instance.agentID] = evaluated.priority
            if occupancy.isKnown, let reason = evaluated.reason {
                reasonsByAgentID[instance.agentID] = reason
            }
        }

        func priority(for instance: AgentWorkflowInstance, fallbackOffset: Int) -> AgentWorkflowCandidatePriority {
            priorityByAgentID[instance.agentID] ?? AgentWorkflowCandidatePriority(
                tier: .otherAvailable,
                recentRunRank: .max,
                matchesPreferredEngine: false,
                matchesPreferredDirectory: false,
                inPreferredRoom: false,
                isSavedBinding: false,
                stableOrder: fallbackOffset
            )
        }

        // Automatic recommendations require verified occupancy.
        // Promote all prioritized tiers (Tiers 0...6: recent partners, preferred Room,
        // saved binding in another Room B, and same-directory in another Room C) into
        // Recommended in strict priority order so Room grouping of remaining ordinary
        // candidates (Tier 7) never scrambles B -> C -> D order.
        let recommended: [AgentWorkflowInstance]
        if occupancy.isKnown {
            recommended = primaryPool
                .enumerated()
                .filter { offset, instance in
                    guard AgentWorkflowRoomGroup.isVerifiedReadyAndFree(instance, occupancy: occupancy) else {
                        return false
                    }
                    return priority(for: instance, fallbackOffset: offset).tier != .otherAvailable
                }
                .sorted { lhs, rhs in
                    priority(for: lhs.element, fallbackOffset: lhs.offset)
                        < priority(for: rhs.element, fallbackOffset: rhs.offset)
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

        var rankedSections: [(section: RoomSection, isPreferred: Bool, bestPriority: AgentWorkflowCandidatePriority)] = []
        for group in allGroups {
            guard let items = remainingByGroupID[group.id], !items.isEmpty else { continue }
            let sortedItems = items.enumerated().sorted { lhs, rhs in
                let leftRank = instanceRank(lhs.element)
                let rightRank = instanceRank(rhs.element)
                if leftRank != rightRank {
                    return leftRank < rightRank
                }
                return priority(for: lhs.element, fallbackOffset: lhs.offset)
                    < priority(for: rhs.element, fallbackOffset: rhs.offset)
            }.map(\.element)
            let bestPriority = priority(for: sortedItems[0], fallbackOffset: .max)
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
            return lhs.section.roomName.localizedCaseInsensitiveCompare(rhs.section.roomName) == .orderedAscending
        }

        let sortedUnavailable = unavailablePool.enumerated().sorted { lhs, rhs in
            let leftRank = instanceRank(lhs.element)
            let rightRank = instanceRank(rhs.element)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return priority(for: lhs.element, fallbackOffset: lhs.offset)
                < priority(for: rhs.element, fallbackOffset: rhs.offset)
        }.map(\.element)

        return Self(
            referenceDirectory: referenceDir?.normalized,
            referenceDisplayDirectory: AgentWorkflowRoomGroup.shortenedDisplayPath(referenceDir?.raw ?? referenceDir?.normalized, homeDirectory: homeDirectory),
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

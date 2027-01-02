import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

/// One live directory shared by conversation and orchestration clients. A failed
/// scan never replaces a valid directory with an empty one.
package actor AgentRuntimeCatalog {
    package struct SnapshotEntry: Sendable {
        package let instance: AgentWorkflowInstance
        package let isStartupSplashSkeleton: Bool
    }

    package nonisolated let hostID: UUID
    private let scan: @Sendable ([AgentWorkflowInstance]) async throws -> [AgentWorkflowObservation]
    private var instances: [AgentWorkflowInstance] = []
    private var startupSplashRuntimes: [AgentID: String] = [:]
    private var refresh: (generation: UInt64, task: Task<[SnapshotEntry], Error>)?
    private var nextRefreshGeneration: UInt64 = 0
    private var onCoalescingInFlightRefresh: (@Sendable () -> Void)?
    private var onWaitingForStaleRefresh: (@Sendable () -> Void)?
    private let bridgeFile: URL?
    private var bridges: [AgentWorkflowBridgeEvidence] = []

    package init(hostID: UUID, bridgeFile: URL? = nil, scan: @escaping @Sendable ([AgentWorkflowInstance]) async throws -> [AgentWorkflowObservation]) {
        self.hostID = hostID
        self.bridgeFile = bridgeFile
        self.scan = scan
    }

    package func loadBridges() throws {
        guard let bridgeFile, FileManager.default.fileExists(atPath: bridgeFile.path) else { return }
        bridges = try JSONDecoder().decode([AgentWorkflowBridgeEvidence].self, from: Data(contentsOf: bridgeFile))
    }

    package func seedBridges(_ saved: [AgentWorkflowBridgeEvidence]) throws {
        var updated = bridges
        for entry in saved where !updated.contains(where: { $0.paneID == entry.paneID }) {
            updated.append(entry)
        }
        if updated != bridges {
            try saveBridges(updated)
        }
    }

    package func setOnCoalescingInFlightRefresh(_ hook: (@Sendable () -> Void)?) {
        onCoalescingInFlightRefresh = hook
    }

    package func setOnWaitingForStaleRefresh(_ hook: (@Sendable () -> Void)?) {
        onWaitingForStaleRefresh = hook
    }

    package func snapshot(refresh: Bool = false, forceFresh: Bool = false) async throws -> [AgentWorkflowInstance] {
        try await snapshotEntries(refresh: refresh, forceFresh: forceFresh).map(\.instance)
    }

    package func snapshotEntries(refresh: Bool = false, forceFresh: Bool = false) async throws -> [SnapshotEntry] {
        if !refresh {
            return currentEntries()
        }
        let minGeneration: UInt64 = forceFresh ? nextRefreshGeneration &+ 1 : 0
        while true {
            try Task.checkCancellation()
            if let active = self.refresh {
                if !forceFresh || active.generation >= minGeneration {
                    if !forceFresh {
                        onCoalescingInFlightRefresh?()
                    }
                    return try await active.task.value
                }
                onWaitingForStaleRefresh?()
                _ = try? await active.task.value
                continue
            }
            nextRefreshGeneration &+= 1
            let generation = nextRefreshGeneration
            let work = Task { try await self.runRefresh(generation: generation) }
            self.refresh = (generation, work)
            return try await work.value
        }
    }

    private func runRefresh(generation: UInt64) async throws -> [SnapshotEntry] {
        defer {
            if self.refresh?.generation == generation {
                self.refresh = nil
            }
        }
        return try await refreshInstances()
    }

    private func currentEntries() -> [SnapshotEntry] {
        instances.map { instance in
            SnapshotEntry(
                instance: instance,
                isStartupSplashSkeleton: instance.readiness == .ready && startupSplashRuntimes[instance.agentID] == instance.processRuntimeID
            )
        }
    }

    private func refreshInstances() async throws -> [SnapshotEntry] {
        let observations = try await scan(instances)
        var panes = Set<UUID>()
        var processes = Set<Int32>()
        var nextSplashRuntimes: [AgentID: String] = [:]
        let next = try observations.map { observation in
            guard
                observation.processID > 1, !observation.processRuntimeID.isEmpty,
                !observation.pluginID.isEmpty, !observation.paneID.isEmpty,
                !observation.conversationID.isEmpty || AgentWorkflowBridgeEvidence.createsConversationOnFirstInput(pluginID: observation.pluginID),
                panes.insert(observation.workspacePane.paneID).inserted,
                processes.insert(observation.processID).inserted else {
                throw AgentWorkflowError("Cannot register ambiguous or unverified Agent processes.")
            }
            let previous = instances.first { observation.matchesProcess($0) }
            if observation.conversationID.isEmpty, let previous, !previous.conversationID.isEmpty {
                throw AgentWorkflowCatalogChanged(observations: observations)
            }
            let instance = observation.instance(hostID: hostID, id: previous?.id ?? UUID())
            if observation.readiness == .ready, observation.isStartupSplashSkeleton {
                nextSplashRuntimes[instance.agentID] = instance.processRuntimeID
            }
            return instance
        }
        instances = next
        startupSplashRuntimes = nextSplashRuntimes
        return currentEntries()
    }

    package func confirm(_ instance: AgentWorkflowInstance) {
        guard let index = instances.firstIndex(where: { $0.matchesProcess(instance) }) else { return }
        instances[index] = instance
        if instance.readiness != .ready {
            startupSplashRuntimes.removeValue(forKey: instance.agentID)
        }
    }

    /// A workflow receipt can bind its first conversation before this directory is refreshed.
    package func seedConfirmedConversations(_ confirmed: [AgentWorkflowInstance]) {
        for index in instances.indices where instances[index].conversationID.isEmpty {
            guard
                let saved = confirmed.first(where: {
                    !$0.conversationID.isEmpty && $0.matchesProcess(instances[index])
                }) else { continue }
            instances[index].conversationID = saved.conversationID
            instances[index].readiness = .unavailable
            instances[index].inputIssue = nil
            startupSplashRuntimes.removeValue(forKey: instances[index].agentID)
        }
    }

    package func recordBridge(_ event: PluginEvent, processID: Int32, runtimeID: String, peer: PluginIngressPeer) throws {
        guard
            let version = event.workflowBridgeVersion, version >= 0,
            let paneID = event.tmuxPane, !paneID.isEmpty, !event.pluginID.isEmpty, !event.sessionID.isEmpty,
            peer.contains(processID: processID, runtimeID: runtimeID) else { return }
        let evidence = AgentWorkflowBridgeEvidence(pluginID: event.pluginID, conversationID: event.sessionID, paneID: paneID, processID: processID, processRuntimeID: runtimeID, version: version)
        if bridges.contains(evidence) {
            return
        }
        var updated = bridges.filter { $0.paneID != paneID }
        updated.append(evidence)
        try saveBridges(updated)
    }

    private func saveBridges(_ updated: [AgentWorkflowBridgeEvidence]) throws {
        if let bridgeFile {
            try FileManager.default.createDirectory(at: bridgeFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: bridgeFile, options: .atomic)
        }
        bridges = updated
    }

    package func hasBridgeObservation(_ event: PluginEvent, peer: PluginIngressPeer) -> Bool {
        bridges.contains {
            $0.pluginID == event.pluginID && $0.conversationID == event.sessionID
                && $0.paneID == event.tmuxPane && $0.version == event.workflowBridgeVersion
                && peer.contains(processID: $0.processID, runtimeID: $0.processRuntimeID)
        }
    }

    package func bridgeIssue(for instance: AgentWorkflowInstance, allowsFirstSubmission: Bool) -> String? {
        if let evidence = bridges.first(where: { $0.matchesProcess(instance) }) {
            return evidence.issue
        }
        if allowsFirstSubmission, AgentWorkflowBridgeEvidence.defersHookUntilFirstPrompt(pluginID: instance.pluginID) {
            return nil
        }
        return "This Agent has not confirmed its CtrlX hook. Refresh its hooks or submit a normal prompt before sending here."
    }
}

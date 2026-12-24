import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

@MainActor
enum OrbieResumeFolderTrust {
    nonisolated static let supportedPluginIDs: Set = ["codex", "antigravity"]

    static func prepare(
        _ proof: AgentSessionIdentity, store: OrbieStore,
        currentRecord: @escaping @MainActor @Sendable () -> OrbieRecord?
    ) async throws -> AgentPromptMonitor.FolderTrust? {
        let source = proof.source, paths = store.paths
        let directory = paths.orbieDirectory.path
        let saved = try await store.load()
        guard
            supportedPluginIDs.contains(source.pluginID), source.workingDirectory == directory,
            let workspace = source.workspaceIdentity, let creation = saved.creation,
            var original = saved.binding,
            let process = AgentProcessBinding(
                paneID: source.paneID, workspacePane: workspace,
                detected: .init(path: directory, pluginID: source.pluginID, processIDs: [proof.processID]),
                runtimeID: { _ in proof.runtimeID }
            ), process.matches(original),
            original.conversationID.isEmpty || original.conversationID == source.sessionID,
            UUID(uuidString: source.sessionID) != nil else { return nil }
        original.conversationID = source.sessionID
        let expected = original
        let checkRecord: @Sendable (OrbieRecord?, AgentProcessBinding) -> Bool = { record, process in
            record?.creation == creation
                && record?.authorizesFolderTrust(original: expected, process: process, directory: directory) == true
        }
        guard checkRecord(saved, process), checkRecord(currentRecord(), process) else { return nil }
        @Dependency(RoomDirectoryClient.self) var directories
        let identify = directories.folderTrustIdentity
        var folders: [String: RoomDirectoryClient.FolderIdentity] = [:]
        for path in [paths.ctrlxRoot.path, paths.orbieDirectory.deletingLastPathComponent().path, directory] {
            guard let identity = await identify(path) else { return nil }
            folders[path] = identity
        }
        let pinnedFolders = folders
        return .init(original: expected, mode: .resume(conversationID: expected.conversationID), authorize: { process in
            for (path, identity) in pinnedFolders {
                guard await identify(path) == identity else { return false }
            }
            return try await checkRecord(store.load(), process)
        }, checkWrite: { process in
            for (path, identity) in pinnedFolders {
                guard RoomDirectoryResolver.verifyFolderTrustIdentity(path) == identity else {
                    throw AgentPromptTrustRevokedError()
                }
            }
            guard checkRecord(currentRecord(), process) else { throw CancellationError() }
        })
    }

    /// Pins directory identity BEFORE exiting an ordinary (non-Orbie) Agent for
    /// manual Exit and Resume. Refuses home directory, symlinks, shared-writable folders,
    /// ACLs, or directory replacement before confirming `.trustFolder`.
    static func prepareManualResume(
        _ proof: AgentSessionIdentity,
        hostID: UUID
    ) async -> AgentPromptMonitor.FolderTrust? {
        let source = proof.source
        guard
            supportedPluginIDs.contains(source.pluginID),
            let workspace = source.workspaceIdentity,
            let processID = Int32(proof.processID),
            UUID(uuidString: source.sessionID) != nil,
            source.workingDirectory.hasPrefix("/") else { return nil }
        @Dependency(RoomDirectoryClient.self) var directories
        let identify = directories.folderTrustIdentity
        guard let pinned = await identify(source.workingDirectory) else { return nil }
        let expected = AgentWorkflowInstance(
            hostID: hostID,
            pluginID: source.pluginID,
            processID: processID,
            processRuntimeID: proof.runtimeID,
            workspacePane: workspace,
            paneID: source.paneID,
            conversationID: source.sessionID,
            displayName: "",
            workingDirectory: source.workingDirectory,
            capabilities: nil,
            readiness: .unavailable
        )
        return .init(
            original: expected,
            mode: .resume(conversationID: source.sessionID),
            authorize: { process in
                guard
                    process.pluginID == source.pluginID,
                    process.paneID == source.paneID,
                    process.workspacePane.isSamePane(as: workspace),
                    process.runtimeID != proof.runtimeID else { return false }
                return await identify(source.workingDirectory) == pinned
            },
            checkWrite: { _ in
                guard RoomDirectoryResolver.verifyFolderTrustIdentity(source.workingDirectory) == pinned else {
                    throw AgentPromptTrustRevokedError()
                }
            }
        )
    }

    /// Pins directory identity BEFORE launching a new Agent pane (New Room, New Agent,
    /// Handoff, Native Fork, Workflow role creation, Orbie/Orbiter creation, Role Recovery).
    static func prepareLaunch(
        pluginID: String,
        mode: AgentFolderTrustLaunchMode,
        directory: String,
        workspace: WorkspacePaneIdentity,
        paneID: String,
        lease: AgentPromptFolderTrustLease? = nil
    ) async -> AgentPromptMonitor.FolderTrust? {
        guard supportedPluginIDs.contains(pluginID), directory.hasPrefix("/") else { return nil }
        @Dependency(RoomDirectoryClient.self) var directories
        let identify = directories.folderTrustIdentity
        guard let pinned = await identify(directory) else { return nil }
        return .init(
            original: nil,
            mode: mode,
            lease: lease,
            authorize: { process in
                guard
                    process.pluginID == pluginID,
                    process.paneID == paneID,
                    process.workspacePane.isSamePane(as: workspace),
                    lease?.isValid != false else { return false }
                return await identify(directory) == pinned
            },
            checkWrite: { _ in
                guard RoomDirectoryResolver.verifyFolderTrustIdentity(directory) == pinned else {
                    throw AgentPromptTrustRevokedError()
                }
            }
        )
    }
}

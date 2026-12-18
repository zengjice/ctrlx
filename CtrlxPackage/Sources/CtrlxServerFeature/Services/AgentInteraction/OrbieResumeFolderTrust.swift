import CtrlxNetworking
import Dependencies
import Foundation

@MainActor
enum OrbieResumeFolderTrust {
    static func prepare(
        _ proof: AgentSessionIdentity, store: OrbieStore,
        currentRecord: @escaping @MainActor @Sendable () -> OrbieRecord?
    ) async throws -> AgentPromptMonitor.FolderTrust? {
        let source = proof.source, paths = store.paths
        let directory = paths.orbieDirectory.path
        let saved = try await store.load()
        guard
            source.pluginID == "codex", source.workingDirectory == directory,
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
        return .init(original: expected, authorize: { process in
            for (path, identity) in pinnedFolders {
                guard await identify(path) == identity else { return false }
            }
            return try await checkRecord(store.load(), process)
        }, checkWrite: { process in
            guard checkRecord(currentRecord(), process) else { throw CancellationError() }
        })
    }
}

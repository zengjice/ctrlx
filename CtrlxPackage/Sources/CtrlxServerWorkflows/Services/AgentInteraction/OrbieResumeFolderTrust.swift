import CtrlxServerCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

@MainActor
package enum OrbieResumeFolderTrust {
    package nonisolated static let supportedPluginIDs: Set = ["codex", "antigravity"]

    package nonisolated static func orbieManagedPaths(in paths: CtrlxPaths) -> [String] {
        [paths.ctrlxRoot.path, paths.orbieDirectory.deletingLastPathComponent().path, paths.orbieDirectory.path]
    }

    package static func pinOrbieFolders(in paths: CtrlxPaths) async -> [String: RoomDirectoryClient.FolderIdentity]? {
        @Dependency(RoomDirectoryClient.self) var directories
        let identify = directories.folderTrustIdentity
        var pinned: [String: RoomDirectoryClient.FolderIdentity] = [:]
        for path in orbieManagedPaths(in: paths) {
            guard let identity = await identify(path) else { return nil }
            pinned[path] = identity
        }
        return pinned
    }

    package nonisolated static func verifyPinnedFolders(_ pinnedFolders: [String: RoomDirectoryClient.FolderIdentity]) throws {
        guard !pinnedFolders.isEmpty else { throw AgentPromptTrustRevokedError() }
        for (path, identity) in pinnedFolders {
            guard RoomDirectoryResolver.verifyFolderTrustIdentity(path) == identity else {
                throw AgentPromptTrustRevokedError()
            }
        }
    }

    package static func isOrbiePane(
        workspace: WorkspacePaneIdentity?,
        directory: String,
        paths: CtrlxPaths,
        liveRecord: OrbieRecord?,
        savedRecord: OrbieRecord?
    ) -> Bool {
        if AgentFolderTrustPath.matches(directory, paths.orbieDirectory.path) {
            return true
        }
        guard let workspace else { return false }
        for record in [liveRecord, savedRecord].compactMap({ $0 }) {
            if record.creation?.pane?.isSamePane(as: workspace) == true || record.binding?.workspacePane.isSamePane(as: workspace) == true {
                return true
            }
        }
        return false
    }

    /// Workspace Recovery cold start can recreate tmux with a new `serverID`.
    /// Match only the main Orbie pane (by managed directory or persisted Orbie pane UUID),
    /// NOT arbitrary Orbiters sharing the same Orbie tmux session, so main Orbie goes
    /// through dedicated verification without degrading while sibling Orbiters retain
    /// ordinary project folder trust.
    package static func isOrbieWorkspaceRecoveryTarget(
        workspace: WorkspacePaneIdentity,
        directory: String,
        paths: CtrlxPaths,
        liveRecord: OrbieRecord?,
        savedRecord: OrbieRecord?
    ) -> Bool {
        if AgentFolderTrustPath.matches(directory, paths.orbieDirectory.path) {
            return true
        }
        for record in [liveRecord, savedRecord].compactMap({ $0 }) {
            if record.creation?.pane?.paneID == workspace.paneID || record.binding?.workspacePane.paneID == workspace.paneID {
                return true
            }
        }
        return false
    }

    /// Dedicated Orbie folder-trust preparation for Workspace Recovery (including cold starts
    /// where tmux `serverID` changed). Preserves global `WorkspacePaneIdentity.isSamePane`
    /// while establishing explicit old->new mapping via persisted `(sessionID, windowID, paneID)`,
    /// verified Orbie session ownership (`@ctrlx-orbie-host-id`), enabled role/creation/binding
    /// evidence, recovery launch record, and all three managed directory identities.
    package static func prepareWorkspaceRecoveryOrbie(
        workspace: WorkspacePaneIdentity,
        runtimeID: String,
        directory: String,
        descriptor: AgentResumeDescriptor,
        record: WorkspaceRecoveryAgentLaunch,
        sessionOrbieHostID: UUID?,
        hostID: UUID,
        store: OrbieStore,
        currentRecord: @escaping @MainActor @Sendable () -> OrbieRecord?,
        checkLaunchOption: @escaping @Sendable () async -> Bool
    ) async throws -> AgentPromptMonitor.FolderTrust? {
        let paths = store.paths
        let orbieDir = paths.orbieDirectory.path
        guard
            supportedPluginIDs.contains(descriptor.pluginID),
            record.kind == .resume,
            record.serverID == workspace.serverID,
            record.runtimePaneID == runtimeID,
            UUID(uuidString: descriptor.sessionID) != nil,
            sessionOrbieHostID == hostID,
            AgentFolderTrustPath.matches(directory, orbieDir),
            AgentFolderTrustPath.matches(descriptor.projectPath, orbieDir) else { return nil }
        let saved = try await store.load()
        guard
            let creation = saved.creation,
            Self.authorizesWorkspaceRecoveryOrbieRecord(
                saved,
                creation: creation,
                workspace: workspace,
                descriptor: descriptor,
                hostID: hostID,
                orbieDir: orbieDir
            ) else { return nil }
        if
            let live = currentRecord(), !Self.authorizesWorkspaceRecoveryOrbieRecord(
                live,
                creation: creation,
                workspace: workspace,
                descriptor: descriptor,
                hostID: hostID,
                orbieDir: orbieDir
            ) {
            return nil
        }
        guard let pinnedFolders = await pinOrbieFolders(in: paths) else { return nil }
        @Dependency(RoomDirectoryClient.self) var directories
        let identify = directories.folderTrustIdentity
        return .init(
            original: nil,
            mode: .resume(conversationID: descriptor.sessionID),
            authorize: { process in
                guard
                    process.pluginID == descriptor.pluginID,
                    process.paneID == runtimeID,
                    process.workspacePane.isSamePane(as: workspace),
                    await checkLaunchOption() else { return false }
                for (path, identity) in pinnedFolders {
                    guard await identify(path) == identity else { return false }
                }
                let latest = try await store.load()
                guard
                    Self.authorizesWorkspaceRecoveryOrbieRecord(
                        latest,
                        creation: creation,
                        workspace: workspace,
                        descriptor: descriptor,
                        hostID: hostID,
                        orbieDir: orbieDir
                    ) else { return false }
                if let live = await MainActor.run(body: currentRecord) {
                    return Self.authorizesWorkspaceRecoveryOrbieRecord(
                        live,
                        creation: creation,
                        workspace: workspace,
                        descriptor: descriptor,
                        hostID: hostID,
                        orbieDir: orbieDir
                    )
                }
                return true
            },
            checkWrite: { process in
                guard
                    process.pluginID == descriptor.pluginID,
                    process.paneID == runtimeID,
                    process.workspacePane.isSamePane(as: workspace) else {
                    throw AgentPromptTrustRevokedError()
                }
                try Self.verifyPinnedFolders(pinnedFolders)
                if
                    let live = currentRecord(), !Self.authorizesWorkspaceRecoveryOrbieRecord(
                        live,
                        creation: creation,
                        workspace: workspace,
                        descriptor: descriptor,
                        hostID: hostID,
                        orbieDir: orbieDir
                    ) {
                    throw AgentPromptTrustRevokedError()
                }
            }
        )
    }

    private nonisolated static func authorizesWorkspaceRecoveryOrbieRecord(
        _ record: OrbieRecord,
        creation: OrbieRecord.Creation,
        workspace: WorkspacePaneIdentity,
        descriptor: AgentResumeDescriptor,
        hostID: UUID,
        orbieDir: String
    ) -> Bool {
        guard
            record.enabled,
            record.hostID == hostID,
            let currentCreation = record.creation,
            currentCreation.id == creation.id,
            currentCreation.pluginID == descriptor.pluginID,
            AgentFolderTrustPath.matches(currentCreation.directory, orbieDir) else { return false }
        guard let anchor = record.binding?.workspacePane ?? currentCreation.pane else { return false }
        guard
            anchor.sessionID == workspace.sessionID,
            anchor.windowID == workspace.windowID,
            anchor.paneID == workspace.paneID else { return false }
        if let creationPane = currentCreation.pane {
            guard creationPane.sessionID == workspace.sessionID, creationPane.paneID == workspace.paneID else { return false }
        }
        if let binding = record.binding {
            guard
                binding.hostID == hostID,
                binding.pluginID == descriptor.pluginID,
                AgentFolderTrustPath.matches(binding.workingDirectory, orbieDir),
                binding.conversationID.isEmpty || binding.conversationID == descriptor.sessionID else { return false }
        }
        return true
    }

    package static func prepare(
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
        guard let pinnedFolders = await pinOrbieFolders(in: paths) else { return nil }
        @Dependency(RoomDirectoryClient.self) var directories
        let identify = directories.folderTrustIdentity
        return .init(original: expected, mode: .resume(conversationID: expected.conversationID), authorize: { process in
            for (path, identity) in pinnedFolders {
                guard await identify(path) == identity else { return false }
            }
            return try await checkRecord(store.load(), process)
        }, checkWrite: { process in
            try Self.verifyPinnedFolders(pinnedFolders)
            guard checkRecord(currentRecord(), process) else { throw CancellationError() }
        })
    }

    /// Pins directory identity BEFORE exiting an ordinary (non-Orbie) Agent for
    /// manual Exit and Resume. Refuses home directory, symlinks, shared-writable folders,
    /// ACLs, or directory replacement before confirming `.trustFolder`.
    package static func prepareManualResume(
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
    package static func prepareLaunch(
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

#if os(macOS)
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import Foundation

    extension AppCoordinator {
        func setupWorkspaceProjects() async {
            let stateRoot = ctrlxPaths?.stateRoot ?? CtrlxPaths().stateRoot
            let cacheDirectory = stateRoot.appendingPathComponent("projects-cache", isDirectory: true)
            workspaceProjectStore.configureCacheDirectory(cacheDirectory)
            workspaceProjectStore.configureSourceResolver { [weak self] in
                await self?.refreshWorkspaceProjectSource()
            }

            if let localHostID = workspaceRecovery?.hostID {
                let fileURL = stateRoot.appendingPathComponent("projects.json")
                let store = HostWorkspaceProjectStore(fileURL: fileURL, hostID: localHostID)
                hostWorkspaceProjects = store
                workspaceProjectStore.configureTransports(
                    localHost: WorkspaceProjectHostTransport { [weak self] request in
                        guard let self else {
                            throw WorkspaceProjectError(code: .unavailable, message: "Host is shutting down.")
                        }
                        return try await self.handleManageWorkspaceProjects(request)
                    },
                    remoteHostProvider: { [weak self] pairID in
                        guard let manager = self?.viewerConnectionManager else { return nil }
                        return WorkspaceProjectHostTransport.remote(pairID: pairID, manager: manager)
                    }
                )
            } else {
                workspaceProjectStore.configureTransports(
                    localHost: nil,
                    remoteHostProvider: { [weak self] pairID in
                        guard let manager = self?.viewerConnectionManager else { return nil }
                        return WorkspaceProjectHostTransport.remote(pairID: pairID, manager: manager)
                    }
                )
            }

            await refreshWorkspaceProjectSource()
        }

        func hostWorkspaceProjectsRevision() async -> Int? {
            guard let hostWorkspaceProjects else { return nil }
            return try? await hostWorkspaceProjects.currentRevision()
        }

        func handleManageWorkspaceProjects(_ request: ManageWorkspaceProjects) async throws -> WorkspaceProjectsResponse {
            guard let hostWorkspaceProjects else {
                return WorkspaceProjectsResponse(
                    hostID: workspaceRecovery?.hostID ?? UUID(),
                    snapshot: WorkspaceProjectsSnapshot(),
                    error: WorkspaceProjectError(code: .unavailable, message: "Workspace Projects storage is still starting on this Mac.")
                )
            }
            let previousRevision = (try? await hostWorkspaceProjects.currentRevision()) ?? 0
            let response = try await hostWorkspaceProjects.handle(request)
            if response.error == nil, response.snapshot.revision > previousRevision {
                workspaceProjectStore.applyLocalHostSnapshot(response.snapshot, hostID: hostWorkspaceProjects.hostID)
                Task { [weak connectedViewerManager] in
                    await connectedViewerManager?.pushSessionStateToAll()
                }
            }
            return response
        }

        /// Re-evaluates whether this Mac should back Workspace Projects with the hosted metered
        /// Relay account, a designated remote Primary Mac Host (self-hosted `open` mode), or
        /// its own local `HostWorkspaceProjectStore`.
        public func refreshWorkspaceProjectSource() async {
            @Dependency(RelayAccessClient.self) var accessClient
            var probes: [WorkspaceProjectSourceResolver.CredentialProbe] = [.init()]
            for viewer in settings.pairedViewers {
                probes.append(.init(pairID: viewer.id, role: "host"))
            }
            for host in settings.pairedHosts {
                probes.append(.init(pairID: host.id, role: "viewer"))
            }
            let remoteHosts = settings.pairedHosts.map { host in
                let connection = viewerConnectionManager?.connection(for: host.id)
                return WorkspaceProjectSourceResolver.RemoteHostCandidate(
                    pairID: host.id,
                    hostID: remoteRoomStore?.workspaceCatalogsByHost[host.id]?.scope.hostID,
                    hostName: host.displayName,
                    isConnected: connection?.isHostConnected == true,
                    supportsWorkspaceProjects: connection?.relayClient.hostSupportsWorkspaceProjects == true
                )
            }
            _ = await workspaceProjectStore.resolveAndConfigure(
                serverURL: settings.externalServerURL,
                credentialProbes: probes,
                preferredPrimaryPairID: settings.primaryProjectHostPairID,
                remoteHosts: remoteHosts,
                localHostID: workspaceRecovery?.hostID,
                accessClient: accessClient
            )
        }
    }
#endif

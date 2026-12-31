#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxCore
    import CtrlxNetworking
    import Dependencies
    import Foundation

    extension AppCoordinator {
        package func setupWorkspaceRooms() async {
            let stateRoot = ctrlxPaths?.stateRoot ?? CtrlxPaths().stateRoot
            let cacheDirectory = stateRoot.appendingPathComponent("rooms-cache", isDirectory: true)
            workspaceRoomStore.configureCacheDirectory(cacheDirectory)
            workspaceRoomStore.configureSourceResolver { [weak self] in
                await self?.refreshWorkspaceRoomSource()
            }
            workspaceRoomStore.onNotesReconcileStateChanged = { [weak self] in
                self?.refreshResourceRooms()
            }

            if let localHostID = workspaceRecovery?.hostID {
                let fileURL = stateRoot.appendingPathComponent("rooms.json")
                let store = HostWorkspaceRoomStore(fileURL: fileURL, hostID: localHostID)
                hostWorkspaceRooms = store
                workspaceRoomStore.configureTransports(
                    localHost: WorkspaceRoomHostTransport { [weak self] request in
                        guard let self else {
                            throw WorkspaceRoomError(code: .unavailable, message: "Host is shutting down.")
                        }
                        return try await self.handleManageWorkspaceRooms(request)
                    },
                    remoteHostProvider: { [weak self] pairID in
                        guard let manager = self?.viewerConnectionManager else { return nil }
                        return WorkspaceRoomHostTransport.remote(pairID: pairID, manager: manager)
                    }
                )
            } else {
                workspaceRoomStore.configureTransports(
                    localHost: nil,
                    remoteHostProvider: { [weak self] pairID in
                        guard let manager = self?.viewerConnectionManager else { return nil }
                        return WorkspaceRoomHostTransport.remote(pairID: pairID, manager: manager)
                    }
                )
            }

            await refreshWorkspaceRoomSource()
        }

        package func hostWorkspaceRoomsRevision() async -> Int? {
            guard let hostWorkspaceRooms else { return nil }
            return try? await hostWorkspaceRooms.currentRevision()
        }

        package func handleManageWorkspaceRooms(_ request: ManageWorkspaceRooms) async throws -> WorkspaceRoomsResponse {
            guard let hostWorkspaceRooms else {
                return WorkspaceRoomsResponse(
                    hostID: workspaceRecovery?.hostID ?? UUID(),
                    snapshot: WorkspaceRoomsSnapshot(),
                    error: WorkspaceRoomError(code: .unavailable, message: "Workspace Rooms storage is still starting on this Mac.")
                )
            }
            let previousRevision = (try? await hostWorkspaceRooms.currentRevision()) ?? 0
            let response = try await hostWorkspaceRooms.handle(request)
            if response.error == nil, response.snapshot.revision > previousRevision {
                workspaceRoomStore.applyLocalHostSnapshot(response.snapshot, hostID: hostWorkspaceRooms.hostID)
                Task { [weak connectedViewerManager] in
                    await connectedViewerManager?.pushSessionStateToAll()
                }
            }
            return response
        }

        /// Re-evaluates whether this Mac should back unified Workspace Rooms with the hosted metered
        /// Relay account, a designated remote Primary Mac Host (self-hosted `open` mode), or
        /// its own local `HostWorkspaceRoomStore`.
        public func refreshWorkspaceRoomSource() async {
            @Dependency(RelayAccessClient.self) var accessClient
            var probes: [WorkspaceRoomSourceResolver.CredentialProbe] = [.init()]
            for viewer in settings.pairedViewers {
                probes.append(.init(pairID: viewer.id, role: "host"))
            }
            for host in settings.pairedHosts {
                probes.append(.init(pairID: host.id, role: "viewer"))
            }
            let remoteHosts = settings.pairedHosts.map { host in
                let connection = viewerConnectionManager?.connection(for: host.id)
                return WorkspaceRoomSourceResolver.RemoteHostCandidate(
                    pairID: host.id,
                    hostID: remoteRoomStore?.workspaceCatalogsByHost[host.id]?.scope.hostID,
                    hostName: host.displayName,
                    isConnected: connection?.isHostConnected == true,
                    supportsWorkspaceRooms: connection?.relayClient.hostSupportsWorkspaceRooms == true
                )
            }
            _ = await workspaceRoomStore.resolveAndConfigure(
                serverURL: settings.externalServerURL,
                credentialProbes: probes,
                preferredPrimaryPairID: settings.primaryRoomHostPairID,
                remoteHosts: remoteHosts,
                localHostID: workspaceRecovery?.hostID,
                accessClient: accessClient
            )
            refreshResourceRooms()
        }
    }
#endif

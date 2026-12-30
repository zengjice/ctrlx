#if os(macOS)
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import Foundation

    extension AppCoordinator {
        /// Updates key-bound cross-Host Project Workflow delegation authorization for a paired Viewer.
        @discardableResult
        public func setViewerProjectWorkflowAuthorization(
            allowsAllProjects: Bool,
            allowedProjectIDs: Set<UUID> = [],
            for viewerID: String
        ) async -> Bool {
            let updated = settings.setViewerProjectWorkflowAuthorization(
                allowsAllProjects: allowsAllProjects,
                allowedProjectIDs: allowedProjectIDs,
                for: viewerID
            )
            if updated, !allowsAllProjects {
                // #2: Immediately revoke reservations and in-flight write permits for any Project
                // removed by narrowing `[P, Q] -> [Q]` or `allowsAll -> [Q]`.
                try? await agentWorkflowDelegatedStore?.revokeCoordinator(
                    pairID: viewerID,
                    keepingProjects: allowedProjectIDs
                )
            }
            return updated
        }

        /// Revokes cross-Host Project Workflow delegation authorization and immediately
        /// clears any active reservations held by that paired Coordinator Host.
        @discardableResult
        public func revokeViewerProjectWorkflowAuthorization(for viewerID: String) async -> Bool {
            let updated = settings.revokeViewerProjectWorkflowAuthorization(for: viewerID)
            try? await agentWorkflowDelegatedStore?.revokeCoordinator(pairID: viewerID)
            return updated
        }

        func makeRemoteWorkflowPeerClient() -> RemoteWorkflowPeerClient {
            RemoteWorkflowPeerClient(
                catalog: { [weak self] hostID, projectID, runID in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    return try await sendRemoteWorkflowRequest(.catalog(projectID: projectID, runID: runID), to: hostID)
                },
                reserve: { [weak self] hostID, projectID, runID, agentIDs, expiresAt in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    _ = try await sendRemoteWorkflowRequest(
                        .reserve(projectID: projectID, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: expiresAt),
                        to: hostID
                    )
                },
                releaseReservation: { [weak self] hostID, runID in
                    guard let self else { return }
                    _ = try await sendRemoteWorkflowRequest(.releaseReservation(runID: runID), to: hostID)
                },
                stageAttachmentChunk: { [weak self] hostID, request in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(.stageAttachmentChunk(request), to: hostID)
                    return response.stagedAttachmentComplete ?? false
                },
                dispatchInvocation: { [weak self] hostID, request in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(.dispatchInvocation(request), to: hostID)
                    guard let snapshot = response.invocation else {
                        throw AgentWorkflowError("Participant Host did not return a delegated invocation snapshot.")
                    }
                    return snapshot
                },
                invocationStatus: { [weak self] hostID, runID, invocationID in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(
                        .invocationStatus(runID: runID, invocationID: invocationID),
                        to: hostID
                    )
                    guard let snapshot = response.invocation else {
                        throw AgentWorkflowError("Participant Host did not return an invocation status snapshot.")
                    }
                    return snapshot
                },
                invocationResultText: { [weak self] hostID, runID, invocationID, offset in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(
                        .invocationResultText(runID: runID, invocationID: invocationID, offset: offset),
                        to: hostID
                    )
                    guard let page = response.resultText else {
                        throw AgentWorkflowError("Participant Host did not return a result text page.")
                    }
                    return page
                },
                controlInvocation: { [weak self] hostID, projectID, runID, invocationID, action in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(
                        .controlInvocation(projectID: projectID, runID: runID, invocationID: invocationID, action: action),
                        to: hostID
                    )
                    guard let snapshot = response.invocation else {
                        throw AgentWorkflowError("Participant Host did not return a control snapshot.")
                    }
                    return snapshot
                },
                provisionRole: { [weak self] hostID, request in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(.provisionRole(request), to: hostID)
                    guard let instance = response.provisionedInstance else {
                        throw AgentWorkflowError("Participant Host did not return the auto-created Agent.")
                    }
                    return AgentWorkflowProvisionedResult(
                        instance: instance,
                        launchedModelSelection: response.launchedModelSelection
                    )
                },
                verifyCandidate: { [weak self] hostID, projectID, directory, manifestText in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(
                        .verifyCandidate(projectID: projectID, directory: directory, manifestText: manifestText),
                        to: hostID
                    )
                    guard response.verifiedCandidate == true else {
                        throw AgentWorkflowError("Participant Host rejected the candidate release manifest.")
                    }
                },
                launchModelCatalog: { [weak self] hostID, projectID, pluginID, providerID, refresh, workingDirectory in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response: RemoteWorkflowResponse
                    do {
                        response = try await sendRemoteWorkflowRequest(
                            .launchModelCatalog(
                                projectID: projectID,
                                pluginID: pluginID,
                                providerID: providerID,
                                refresh: refresh,
                                workingDirectory: workingDirectory
                            ),
                            to: hostID
                        )
                    } catch {
                        if Self.isUnsupportedRemoteModelRequestError(error) {
                            let name = await hostDisplayName(for: hostID)
                            throw AgentWorkflowError("Update CtrlX on \(name) to load remote models and effort options.")
                        }
                        throw error
                    }
                    guard let catalog = response.launchCatalog else {
                        let name = await hostDisplayName(for: hostID)
                        throw AgentWorkflowError("\(name) did not return a launch model catalog.")
                    }
                    return catalog
                },
                instanceModels: { [weak self] hostID, projectID, instance, refresh in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response: RemoteWorkflowResponse
                    do {
                        response = try await sendRemoteWorkflowRequest(
                            .instanceModels(projectID: projectID, instance: instance, refresh: refresh),
                            to: hostID
                        )
                    } catch {
                        if Self.isUnsupportedRemoteModelRequestError(error) {
                            let name = await hostDisplayName(for: hostID)
                            throw AgentWorkflowError("Update CtrlX on \(name) to load remote models and effort options.")
                        }
                        throw error
                    }
                    guard let snapshot = response.modelSnapshot else {
                        let name = await hostDisplayName(for: hostID)
                        throw AgentWorkflowError("\(name) did not return a model snapshot for this Agent.")
                    }
                    return snapshot
                }
            )
        }

        nonisolated private static func isUnsupportedRemoteModelRequestError(_ error: Error) -> Bool {
            let message = error.localizedDescription.lowercased()
            return message.contains("could not be read because it isn't in the correct format")
                || message.contains("data corrupted")
                || message.contains("keynotfound")
                || message.contains("unknown")
                || message.contains("unsupported")
        }

        nonisolated static func validateRemoteWorkflowPeerCapabilities(
            request: RemoteWorkflowRequest,
            isConnected: Bool,
            hostProjectWorkflowVersion: Int?,
            hostSupportsRemoteModels: Bool,
            hostName: String
        ) throws {
            guard isConnected else {
                throw AgentWorkflowError("\(hostName) is offline or not paired with this Coordinator Host.")
            }
            guard hostProjectWorkflowVersion == AgentWorkflowWire.projectWorkflowVersion else {
                throw AgentWorkflowError("Update CtrlX on \(hostName) to participate in cross-Host Project workflows.")
            }
            if request.requiresRemoteModelsCapability, !hostSupportsRemoteModels {
                throw AgentWorkflowError("Update CtrlX on \(hostName) to load remote models and effort options.")
            }
        }

        private func sendRemoteWorkflowRequest(
            _ request: RemoteWorkflowRequest,
            to targetHostID: UUID
        ) async throws -> RemoteWorkflowResponse {
            let name = hostDisplayName(for: targetHostID)
            let connection = pairID(forRemoteHostID: targetHostID).flatMap { viewerConnectionManager?.connection(for: $0) }
            try Self.validateRemoteWorkflowPeerCapabilities(
                request: request,
                isConnected: connection?.isHostConnected == true,
                hostProjectWorkflowVersion: connection?.relayClient.hostProjectWorkflowVersion,
                hostSupportsRemoteModels: connection?.relayClient.hostSupportsRemoteWorkflowModels == true,
                hostName: name
            )
            guard let connection else {
                throw AgentWorkflowError("\(name) is offline or not paired with this Coordinator Host.")
            }
            let spec = ManageAgentWorkflows(
                .remoteWorkflow(request),
                expectedHostID: targetHostID,
                projectWorkflowVersion: AgentWorkflowWire.projectWorkflowVersion
            )
            let reply = try await connection.sendCommand(spec, paneId: "").get()
            guard reply.success, let workflow = reply.agentWorkflow, let remote = workflow.remoteWorkflow else {
                throw AgentWorkflowError(reply.error ?? "Participant Host rejected the delegated workflow request.")
            }
            return remote
        }

        func pairID(forRemoteHostID hostID: UUID) -> String? {
            guard let catalogs = remoteRoomStore?.workspaceCatalogsByHost else { return nil }
            for (pairID, catalog) in catalogs where catalog.scope.hostID == hostID {
                guard workspaceProjectStore.allowsRemoteHost(pairID: pairID) else { continue }
                return pairID
            }
            return nil
        }

        func projectWorkflowHostDisplayNames() -> [UUID: String] {
            var names: [UUID: String] = [:]
            if let localHostID = workspaceRecovery?.hostID, workspaceProjectStore.allowsLocalHostForProjects() {
                @Dependency(DeviceNameClient.self) var deviceName
                let name = deviceName.current().trimmingCharacters(in: .whitespacesAndNewlines)
                names[localHostID] = name.isEmpty ? "This Mac" : name
            }
            if let catalogs = remoteRoomStore?.workspaceCatalogsByHost {
                for host in settings.pairedHosts where workspaceProjectStore.allowsRemoteHost(pairID: host.id) {
                    if let remoteHostID = catalogs[host.id]?.scope.hostID {
                        names[remoteHostID] = host.displayName
                    }
                }
            }
            return names
        }

        private func hostDisplayName(for hostID: UUID) -> String {
            projectWorkflowHostDisplayNames()[hostID] ?? "Host \(hostID.uuidString.prefix(8))"
        }

        /// Verifies authoritative Project membership for all participating Agents right before
        /// starting a cross-Host Project workflow (blocks offline cache and moved-out Agents).
        func verifyProjectWorkflowMembership(
            projectID: UUID,
            members: [WorkspaceProjectMember]
        ) async throws {
            do {
                let agentIDs = members.map { AgentID(hostID: $0.hostID, paneID: $0.paneID) }
                _ = try await workspaceProjectStore.verifyFreshMembership(projectID: projectID, requiredAgents: agentIDs)
            } catch {
                throw AgentWorkflowError(error.localizedDescription)
            }
        }

        /// Aggregates Coordinator + authorized paired Participant Host instances belonging to `projectID`.
        /// Enables mobile Viewers paired only to this Coordinator Host to inspect & start cross-Host workflows.
        func buildProjectWorkflowCatalog(
            projectID: UUID,
            localHostID: UUID,
            peerClient: RemoteWorkflowPeerClient
        ) async throws -> AgentWorkflowProjectCatalog {
            let project: WorkspaceProject
            if let fresh = try? await workspaceProjectStore.verifyFreshMembership(projectID: projectID, requiredAgents: []) {
                project = fresh
            } else if let cached = workspaceProjectStore.project(id: projectID) {
                project = cached
            } else {
                throw AgentWorkflowError("This Project could not be found. Refresh Projects and try again.")
            }

            let memberKeys = Set(project.members.map { "\($0.hostID.uuidString.lowercased()):\($0.paneID.uuidString.lowercased())" })
            func isMember(_ instance: AgentWorkflowInstance) -> Bool {
                memberKeys.contains("\(instance.hostID.uuidString.lowercased()):\(instance.workspacePane.paneID.uuidString.lowercased())")
            }

            var collectedInstances: [AgentWorkflowInstance] = []
            var hostStatuses: [AgentWorkflowProjectCatalog.HostStatus] = []
            let names = projectWorkflowHostDisplayNames()

            // Local Coordinator Host
            if workspaceProjectStore.allowsLocalHostForProjects() {
                let localInstances = (try? await agentWorkflowService?.refreshInstancesCatalog()) ?? []
                let localLaunch = try? await workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: false)
                collectedInstances.append(contentsOf: localInstances.filter(isMember))
                hostStatuses.append(
                    AgentWorkflowProjectCatalog.HostStatus(
                        hostID: localHostID,
                        hostName: names[localHostID] ?? "This Mac",
                        homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
                        isConnected: true,
                        isAuthorized: true,
                        launchCatalog: localLaunch,
                        supportsRemoteModels: true
                    )
                )
            }

            // Participating remote Hosts (those with members in this Project, plus connected
            // paired Hosts belonging to the active account #12)
            var candidateRemoteHosts = Set(project.members.map(\.hostID))
            candidateRemoteHosts.remove(localHostID)
            if let catalogs = remoteRoomStore?.workspaceCatalogsByHost {
                for host in settings.pairedHosts where workspaceProjectStore.allowsRemoteHost(pairID: host.id) {
                    if let remoteID = catalogs[host.id]?.scope.hostID, remoteID != localHostID {
                        candidateRemoteHosts.insert(remoteID)
                    }
                }
            }

            for remoteHostID in candidateRemoteHosts.sorted(by: { $0.uuidString < $1.uuidString }) {
                let hostName = names[remoteHostID] ?? "Host \(remoteHostID.uuidString.prefix(8))"
                guard
                    let pairID = pairID(forRemoteHostID: remoteHostID),
                    let connection = viewerConnectionManager?.connection(for: pairID),
                    connection.isHostConnected else {
                    hostStatuses.append(
                        AgentWorkflowProjectCatalog.HostStatus(
                            hostID: remoteHostID,
                            hostName: hostName,
                            isConnected: false,
                            isAuthorized: false,
                            issue: "\(hostName) is offline or not paired with this Coordinator Host.",
                            supportsRemoteModels: false
                        )
                    )
                    continue
                }
                do {
                    let remote = try await peerClient.catalog(remoteHostID, projectID, nil)
                    let matching = (remote.instances ?? []).filter(isMember)
                    collectedInstances.append(contentsOf: matching)
                    hostStatuses.append(
                        AgentWorkflowProjectCatalog.HostStatus(
                            hostID: remoteHostID,
                            hostName: hostName,
                            homeDirectory: remote.homeDirectory,
                            isConnected: true,
                            isAuthorized: true,
                            launchCatalog: remote.launchCatalog,
                            supportsRemoteModels: connection.relayClient.hostSupportsRemoteWorkflowModels && (remote.supportsRemoteModels == true)
                        )
                    )
                } catch {
                    hostStatuses.append(
                        AgentWorkflowProjectCatalog.HostStatus(
                            hostID: remoteHostID,
                            hostName: hostName,
                            isConnected: true,
                            isAuthorized: false,
                            issue: error.localizedDescription,
                            supportsRemoteModels: false
                        )
                    )
                }
            }

            return AgentWorkflowProjectCatalog(
                projectID: projectID,
                instances: collectedInstances,
                hosts: hostStatuses
            )
        }
    }
#endif

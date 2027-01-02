#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxCore
    import CtrlxNetworking
    import Dependencies
    import Foundation

    extension AppCoordinator {
        /// Updates key-bound cross-Host Room Workflow delegation authorization for a paired Viewer.
        @discardableResult
        public func setViewerRoomWorkflowAuthorization(
            allowsAllRooms: Bool,
            allowedRoomIDs: Set<UUID> = [],
            for viewerID: String
        ) async -> Bool {
            let updated = settings.setViewerRoomWorkflowAuthorization(
                allowsAllRooms: allowsAllRooms,
                allowedRoomIDs: allowedRoomIDs,
                for: viewerID
            )
            if updated, !allowsAllRooms {
                try? await agentWorkflowDelegatedStore?.revokeCoordinator(
                    pairID: viewerID,
                    keepingRooms: allowedRoomIDs
                )
            }
            return updated
        }

        /// Revokes cross-Host Room Workflow delegation authorization and immediately
        /// clears any active reservations held by that paired Coordinator Host.
        @discardableResult
        public func revokeViewerRoomWorkflowAuthorization(for viewerID: String) async -> Bool {
            let updated = settings.revokeViewerRoomWorkflowAuthorization(for: viewerID)
            try? await agentWorkflowDelegatedStore?.revokeCoordinator(pairID: viewerID)
            return updated
        }

        package func makeRemoteWorkflowPeerClient() -> RemoteWorkflowPeerClient {
            RemoteWorkflowPeerClient(
                catalog: { [weak self] hostID, roomID, runID in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    return try await sendRemoteWorkflowRequest(.catalog(roomID: roomID, runID: runID), to: hostID)
                },
                reserve: { [weak self] hostID, roomID, runID, agentIDs, expiresAt in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    _ = try await sendRemoteWorkflowRequest(
                        .reserve(roomID: roomID, runID: runID, agentIDs: agentIDs, authorizationExpiresAt: expiresAt),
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
                controlInvocation: { [weak self] hostID, roomID, runID, invocationID, action in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(
                        .controlInvocation(roomID: roomID, runID: runID, invocationID: invocationID, action: action),
                        to: hostID
                    )
                    return try RemoteAgentWorkflowTransport.decodeControlInvocationResponse(response)
                },
                provisionRole: { [weak self] hostID, request in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(.provisionRole(request), to: hostID)
                    if let recovery = response.forkRecoverySession {
                        throw AgentForkService.WorkflowForkCreatedSessionError(
                            underlyingMessage: response.forkRecoveryMessage ?? "Forked session was created before the tab could launch.",
                            createdSession: recovery
                        )
                    }
                    if let blockedReason = response.forkCopyBlockedReason {
                        throw AgentForkService.WorkflowForkOutcomeUnknownError(reason: blockedReason)
                    }
                    guard let instance = response.provisionedInstance else {
                        throw AgentWorkflowError("Participant Host did not return the auto-created Agent.")
                    }
                    return AgentWorkflowProvisionedResult(
                        instance: instance,
                        launchedModelSelection: response.launchedModelSelection
                    )
                },
                recycleProvisionedRole: { [weak self] hostID, request in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(.recycleProvisionedRole(request), to: hostID)
                    guard let outcome = response.recycleOutcome else {
                        throw AgentWorkflowError("Participant Host did not return an auto-recycle outcome.")
                    }
                    return outcome
                },
                verifyCandidate: { [weak self] hostID, roomID, directory, manifestText in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response = try await sendRemoteWorkflowRequest(
                        .verifyCandidate(roomID: roomID, directory: directory, manifestText: manifestText),
                        to: hostID
                    )
                    guard response.verifiedCandidate == true else {
                        throw AgentWorkflowError("Participant Host rejected the candidate release manifest.")
                    }
                },
                launchModelCatalog: { [weak self] hostID, roomID, pluginID, providerID, refresh, workingDirectory in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response: RemoteWorkflowResponse
                    do {
                        response = try await sendRemoteWorkflowRequest(
                            .launchModelCatalog(
                                roomID: roomID,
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
                instanceModels: { [weak self] hostID, roomID, instance, refresh in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    let response: RemoteWorkflowResponse
                    do {
                        response = try await sendRemoteWorkflowRequest(
                            .instanceModels(roomID: roomID, instance: instance, refresh: refresh),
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
                },
                validateAcceptanceSupport: { [weak self] hostID in
                    guard let self else { throw AgentWorkflowError("The Host is shutting down.") }
                    try await self.validateRemoteHostWorkflowAcceptance(hostID: hostID)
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

        package nonisolated static func validateRemoteWorkflowPeerCapabilities(
            request: RemoteWorkflowRequest,
            isConnected: Bool,
            hostRoomWorkflowVersion: Int?,
            hostSupportsRemoteModels: Bool,
            hostSupportsWorkflowEnhancements: Bool = false,
            hostSupportsWorkflowAcceptance: Bool = false,
            hostName: String
        ) throws {
            guard isConnected else {
                throw AgentWorkflowError("\(hostName) is offline or not paired with this Coordinator Host.")
            }
            guard hostRoomWorkflowVersion == AgentWorkflowWire.roomWorkflowVersion else {
                throw AgentWorkflowError("Update CtrlX on \(hostName) to participate in cross-Host Room workflows.")
            }
            if request.requiresRemoteModelsCapability, !hostSupportsRemoteModels {
                throw AgentWorkflowError("Update CtrlX on \(hostName) to load remote models and effort options.")
            }
            if request.requiresEnhancementsCapability, !hostSupportsWorkflowEnhancements {
                throw AgentWorkflowError("Update CtrlX on \(hostName) to use workflow auto-create Fork or auto-recycle.")
            }
            if request.requiresAcceptanceCapability, !hostSupportsWorkflowAcceptance {
                throw AgentWorkflowError("Update CtrlX on \(hostName) to run workflow acceptance verification steps with return-to-loop.")
            }
        }

        func validateRemoteHostWorkflowEnhancements(hostID targetHostID: UUID) throws {
            let name = hostDisplayName(for: targetHostID)
            let connection = pairID(forRemoteHostID: targetHostID).flatMap { viewerConnectionManager?.connection(for: $0) }
            guard connection?.isHostConnected == true else {
                throw AgentWorkflowStartRejection("\(name) is offline or not paired with this Coordinator Host.")
            }
            guard connection?.relayClient.hostRoomWorkflowVersion == AgentWorkflowWire.roomWorkflowVersion else {
                throw AgentWorkflowStartRejection("Update CtrlX on \(name) to participate in cross-Host Room workflows.")
            }
            guard connection?.relayClient.hostSupportsWorkflowEnhancements == true else {
                throw AgentWorkflowStartRejection("Update CtrlX on \(name) to use workflow auto-create Fork or auto-recycle.")
            }
        }

        func validateRemoteHostWorkflowAcceptance(hostID targetHostID: UUID) throws {
            let name = hostDisplayName(for: targetHostID)
            let connection = pairID(forRemoteHostID: targetHostID).flatMap { viewerConnectionManager?.connection(for: $0) }
            guard connection?.isHostConnected == true else {
                throw AgentWorkflowStartRejection("\(name) is offline or not paired with this Coordinator Host.")
            }
            guard connection?.relayClient.hostRoomWorkflowVersion == AgentWorkflowWire.roomWorkflowVersion else {
                throw AgentWorkflowStartRejection("Update CtrlX on \(name) to participate in cross-Host Room workflows.")
            }
            guard connection?.relayClient.hostSupportsWorkflowAcceptance == true else {
                throw AgentWorkflowStartRejection("Update CtrlX on \(name) to run workflow acceptance verification (Verify test cases / return-to-loop).")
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
                hostRoomWorkflowVersion: connection?.relayClient.hostRoomWorkflowVersion,
                hostSupportsRemoteModels: connection?.relayClient.hostSupportsRemoteWorkflowModels == true,
                hostSupportsWorkflowEnhancements: connection?.relayClient.hostSupportsWorkflowEnhancements == true,
                hostSupportsWorkflowAcceptance: connection?.relayClient.hostSupportsWorkflowAcceptance == true,
                hostName: name
            )
            guard let connection else {
                throw AgentWorkflowError("\(name) is offline or not paired with this Coordinator Host.")
            }
            let spec = ManageAgentWorkflows(
                .remoteWorkflow(request),
                expectedHostID: targetHostID,
                roomWorkflowVersion: AgentWorkflowWire.roomWorkflowVersion
            )
            let reply = try await connection.sendCommand(spec, paneId: "").get()
            guard reply.success, let workflow = reply.agentWorkflow, let remote = workflow.remoteWorkflow else {
                throw AgentWorkflowError(reply.error ?? "Participant Host rejected the delegated workflow request.")
            }
            return remote
        }

        package func pairID(forRemoteHostID hostID: UUID) -> String? {
            guard let catalogs = remoteRoomStore?.workspaceCatalogsByHost else { return nil }
            for (pairID, catalog) in catalogs where catalog.scope.hostID == hostID {
                guard workspaceRoomStore.allowsRemoteHost(pairID: pairID) else { continue }
                return pairID
            }
            return nil
        }

        package func roomWorkflowHostDisplayNames() -> [UUID: String] {
            var names: [UUID: String] = [:]
            if let localHostID = workspaceRecovery?.hostID, workspaceRoomStore.allowsLocalHostForRooms() {
                @Dependency(DeviceNameClient.self) var deviceName
                let name = deviceName.current().trimmingCharacters(in: .whitespacesAndNewlines)
                names[localHostID] = name.isEmpty ? "This Mac" : name
            }
            if let catalogs = remoteRoomStore?.workspaceCatalogsByHost {
                for host in settings.pairedHosts where workspaceRoomStore.allowsRemoteHost(pairID: host.id) {
                    if let remoteHostID = catalogs[host.id]?.scope.hostID {
                        names[remoteHostID] = host.displayName
                    }
                }
            }
            return names
        }

        private func hostDisplayName(for hostID: UUID) -> String {
            roomWorkflowHostDisplayNames()[hostID] ?? "Host \(hostID.uuidString.prefix(8))"
        }

        /// Verifies authoritative Room membership for all participating Agents right before
        /// starting a cross-Host Room workflow (blocks offline cache and moved-out Agents).
        package func verifyRoomWorkflowMembership(
            roomID: UUID,
            members: [WorkspaceRoomMember]
        ) async throws {
            do {
                let agentIDs = members.map { AgentID(hostID: $0.hostID, paneID: $0.paneID) }
                _ = try await workspaceRoomStore.verifyFreshMembership(roomID: roomID, requiredAgents: agentIDs)
            } catch {
                throw AgentWorkflowError(error.localizedDescription)
            }
        }

        /// Verifies Room membership for a single-Host local workflow start (D1/D6).
        /// Uses a fresh authoritative refresh when online, and falls back to the local cached
        /// Room snapshot when operating in offline read-only cache mode so confirmed local
        /// members can still start and run while ungrouped or non-member Agents are rejected.
        package func verifyLocalRoomWorkflowMembership(
            roomID: UUID,
            members: [WorkspaceRoomMember]
        ) async throws -> String? {
            let room: WorkspaceRoom
            if let fresh = await workspaceRoomStore.refresh(forceFresh: true) {
                guard let found = fresh.room(id: roomID) else {
                    throw AgentWorkflowError("This Room no longer exists.")
                }
                room = found
            } else if workspaceRoomStore.isReadOnlyCache || !workspaceRoomStore.canMutate,
                      let cached = workspaceRoomStore.room(id: roomID) {
                room = cached
            } else {
                throw AgentWorkflowError("This Room could not be found. Refresh Rooms and try again.")
            }
            for member in members {
                let agentID = AgentID(hostID: member.hostID, paneID: member.paneID)
                guard room.contains(agentID: agentID) else {
                    throw AgentWorkflowError("All participating Agents must belong to Room \"\(room.name)\".")
                }
            }
            return room.name
        }

        /// Resolves the active Room list accepted by `verifyScheduleRoomMembership` on this Host (F7-a).
        /// Shares the exact same `workspaceRoomStore` authority (local, remote primary Host, or Relay account):
        /// refreshes authoritatively first, falling back to cached Rooms only in offline read-only cache mode.
        package func resolveScheduleAvailableRooms() async throws -> [WorkspaceRoom] {
            if let fresh = await workspaceRoomStore.refresh(forceFresh: true) {
                return fresh.rooms
            }
            if workspaceRoomStore.isReadOnlyCache || !workspaceRoomStore.canMutate {
                return workspaceRoomStore.rooms
            }
            throw AgentScheduleError("Workspace Rooms could not be verified right now. Refresh Rooms and try again.", code: "room_unavailable")
        }

        /// Verifies Room existence and membership for scheduled Workflow saves and preflight (R9-a).
        /// Aligns 1-to-1 with `AgentWorkflowService`'s start checks:
        /// - Cross-Host participation (`requiresFreshAuthoritative == true`) requires a fresh authoritative refresh
        ///   and NEVER falls back to offline cache (throwing `room_unavailable` -> `.busy` when unavailable).
        /// - Single-Host local participation falls back to cache ONLY in offline read-only cache mode
        ///   (`isReadOnlyCache || !canMutate`), matching `verifyLocalRoomWorkflowMembership`.
        /// - Confirmed Room deletion or non-membership throws `AgentWorkflowError` -> `.driftPause`.
        package func verifyScheduleRoomMembership(
            roomID: UUID,
            members: [WorkspaceRoomMember],
            requiresFreshAuthoritative: Bool
        ) async throws {
            let room: WorkspaceRoom
            if let fresh = await workspaceRoomStore.refresh(forceFresh: true) {
                guard let found = fresh.room(id: roomID) else {
                    throw AgentWorkflowError("This Room no longer exists.")
                }
                room = found
            } else if requiresFreshAuthoritative {
                throw AgentScheduleError("Cannot verify Room membership while offline or unavailable.", code: "room_unavailable")
            } else if workspaceRoomStore.isReadOnlyCache || !workspaceRoomStore.canMutate,
                      let cached = workspaceRoomStore.room(id: roomID) {
                room = cached
            } else {
                throw AgentScheduleError("This Room could not be verified right now. Refresh Rooms and try again.", code: "room_unavailable")
            }
            for member in members {
                let agentID = AgentID(hostID: member.hostID, paneID: member.paneID)
                guard room.contains(agentID: agentID) else {
                    throw AgentWorkflowError("All participating Agents must belong to Room \"\(room.name)\".")
                }
            }
        }

        package func roomWorkflowDisplayName(roomID: UUID) -> String? {
            workspaceRoomStore.room(id: roomID)?.name
        }

        /// Aggregates Coordinator + authorized paired Participant Host instances belonging to `roomID`.
        /// Enables mobile Viewers paired only to this Coordinator Host to inspect & start cross-Host workflows.
        package func buildRoomWorkflowCatalog(
            roomID: UUID,
            localHostID: UUID,
            peerClient: RemoteWorkflowPeerClient
        ) async throws -> AgentWorkflowRoomCatalog {
            let room: WorkspaceRoom
            if let fresh = try? await workspaceRoomStore.verifyFreshMembership(roomID: roomID, requiredAgents: []) {
                room = fresh
            } else if let cached = workspaceRoomStore.room(id: roomID) {
                room = cached
            } else {
                throw AgentWorkflowError("This Room could not be found. Refresh Rooms and try again.")
            }

            let memberKeys = Set(room.members.map { "\($0.hostID.uuidString.lowercased()):\($0.paneID.uuidString.lowercased())" })
            func isMember(_ instance: AgentWorkflowInstance) -> Bool {
                memberKeys.contains("\(instance.hostID.uuidString.lowercased()):\(instance.workspacePane.paneID.uuidString.lowercased())")
            }

            var collectedInstances: [AgentWorkflowInstance] = []
            var hostStatuses: [AgentWorkflowRoomCatalog.HostStatus] = []
            let names = roomWorkflowHostDisplayNames()

            // Local Coordinator Host
            if workspaceRoomStore.allowsLocalHostForRooms() {
                let localInstances = (try? await agentWorkflowService?.refreshInstancesCatalog()) ?? []
                let localLaunch = try? await workflowLaunchCatalog(pluginID: nil, providerID: nil, refresh: false)
                collectedInstances.append(contentsOf: localInstances.filter(isMember))
                hostStatuses.append(
                    AgentWorkflowRoomCatalog.HostStatus(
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

            var candidateRemoteHosts = Set(room.members.map(\.hostID))
            candidateRemoteHosts.remove(localHostID)
            if let catalogs = remoteRoomStore?.workspaceCatalogsByHost {
                for host in settings.pairedHosts where workspaceRoomStore.allowsRemoteHost(pairID: host.id) {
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
                        AgentWorkflowRoomCatalog.HostStatus(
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
                    let remote = try await peerClient.catalog(remoteHostID, roomID, nil)
                    let matching = (remote.instances ?? []).filter(isMember)
                    collectedInstances.append(contentsOf: matching)
                    hostStatuses.append(
                        AgentWorkflowRoomCatalog.HostStatus(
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
                        AgentWorkflowRoomCatalog.HostStatus(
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

            return AgentWorkflowRoomCatalog(
                roomID: roomID,
                instances: collectedInstances,
                hosts: hostStatuses
            )
        }
    }
#endif

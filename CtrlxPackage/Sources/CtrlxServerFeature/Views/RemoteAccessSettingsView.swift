import AppKit
import CtrlxCommon
import CtrlxEncryption
import Dependencies
import SwiftUI

/// Settings view for configuring remote access via iOS
public struct RemoteAccessSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PairingManager.self) private var pairingManager
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.e2eeService) private var e2eeService: E2EEService?

    @State private var showCopiedFeedback = false

    public init() { }

    public var body: some View {
        Form {
            // Connection Status Section
            Section {
                connectionStatusRow
            } header: {
                Text("Connection Status")
            } footer: {
                Text("Allow paired devices to view rooms on this Mac.")
                Button("Relay Settings…") { settings.selectedSettingsTab = .relay }
            }

            .settingsAnchor(.connection)

            // Paired Devices Section
            Section {
                pairedViewersContent
            } header: {
                Text("Paired Viewers")
            }

            .settingsAnchor(.pairing)

            EgressGatewaySettingsSection()

            Section {
                reviewInvitationContent
            } header: {
                Text("Review Invitation")
            } footer: {
                Text("Requires an updated Relay with access-key authentication. Anyone holding the invitation can pair with and control this Host. Use a Host prepared for review.")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 400, minHeight: 300)
        .navigationTitle("Remote Access")
        .task(id: settings.externalServerURL) {
            pairingManager.resumeReviewInvitation()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: .init("com.jicezeng.ctrlx.e2e.unpairViewer")
            )
        ) { _ in
            guard let viewer = pairingManager.pairedViewers.first else { return }
            Task {
                await pairingManager.unpair(deviceId: viewer.id)
                await coordinator.connectedViewerManager?.disconnect(from: viewer.id)
                await coordinator.hostEgressGateway.resetViewer(viewerID: viewer.id)
            }
        }
    }

    // MARK: - Connection Status Row

    @ViewBuilder private var reviewInvitationContent: some View {
        if let pending = pairingManager.pendingReviewInvitation {
            LabeledContent("Relay", value: pending.serverURL)
            LabeledContent("Redeem before") {
                Text(pending.expiresAt, format: .dateTime.year().month().day().hour().minute())
            }
            if let token = pairingManager.reviewInvitationToken {
                Text(token)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Button("Copy Invitation") { copyToClipboard(token) }
            } else {
                Text("For security, the token is only shown when created. Use your saved copy, or revoke this invitation and create another.")
                    .foregroundStyle(.secondary)
            }
            Button("Revoke Invitation", role: .destructive) {
                Task { await pairingManager.revokeReviewInvitation() }
            }
            .disabled(pairingManager.isRevokingReviewInvitation)
        } else {
            Button("Create 30-Day Review Invitation") {
                Task { await pairingManager.createReviewInvitation() }
            }
            .disabled(pairingManager.isCreatingReviewInvitation)
            if pairingManager.isCreatingReviewInvitation {
                ProgressView()
            }
        }
        Text("One use. After pairing, access continues until you remove the Viewer in Paired Viewers.")
            .font(.caption)
            .foregroundStyle(.secondary)
        if let error = pairingManager.reviewInvitationError {
            Text(error).foregroundStyle(.red)
        }
    }

    @ViewBuilder private var connectionStatusRow: some View {
        let connectionManager = coordinator.connectedViewerManager
        let combinedState = connectionManager?.combinedState ?? .disconnected

        HStack(spacing: 12) {
            connectionStatusIcon(for: combinedState)
                .font(.title2)

            VStack(alignment: .leading, spacing: 2) {
                Text(statusText(for: combinedState))
                    .font(.headline)

                if
                    let connectedCount = connectionManager?.activeConnections.filter({ $0.isViewerConnected }).count,
                    connectedCount > 0 {
                    Text("\(connectedCount) viewer\(connectedCount == 1 ? "" : "s") connected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            connectionActionButton
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func connectionStatusIcon(for state: ConnectedViewer.ConnectionState) -> some View {
        switch state {
        case .disconnected:
            Symbols.wifiSlash.image
                .foregroundStyle(.secondary)
        case .connecting,
             .reconnecting:
            ProgressView()
                .controlSize(.small)
        case .connected:
            Symbols.wifi.image
                .foregroundStyle(.green)
        case .error:
            Symbols.exclamationmarkTriangle.image
                .foregroundStyle(.red)
        }
    }

    private func statusText(for state: ConnectedViewer.ConnectionState) -> String {
        state.statusText
    }

    @ViewBuilder private var connectionActionButton: some View {
        let connectionManager = coordinator.connectedViewerManager
        let combinedState = connectionManager?.combinedState ?? .disconnected

        if combinedState.isConnected {
            Button("Disconnect") {
                Task {
                    await connectionManager?.disconnectAll()
                }
            }
        } else if case .connecting = combinedState {
            // No button while connecting
            EmptyView()
        } else if case .reconnecting = combinedState {
            Button("Cancel") {
                Task {
                    await connectionManager?.disconnectAll()
                }
            }
        } else if settings.isPaired {
            Button("Connect") {
                Task {
                    await connectionManager?.connectAll()
                }
            }
        }
    }

    // MARK: - Paired Devices Content

    @ViewBuilder private var pairedViewersContent: some View {
        switch pairingManager.state {
        case .idle:
            if pairingManager.hasPairedViewers {
                pairedViewersListView
            } else {
                unpairedView
            }

        case .generatingCode:
            HStack {
                ProgressView()
                    .controlSize(.small)
                Text("Generating pairing code...")
            }

        case let .waitingForPairing(code, expiresAt):
            pairingCodeView(code: code, expiresAt: expiresAt)

        case let .error(message):
            errorView(message: message)
        }
    }

    @ViewBuilder private var pairedViewersListView: some View {
        ForEach(pairingManager.pairedViewers) { viewer in
            ViewerRow(
                viewer: viewer,
                connection: coordinator.connectedViewerManager?.connection(for: viewer.id),
                projects: coordinator.workspaceProjectStore.projects,
                onToggleEgressAuthorization: { enabled in
                    Task {
                        _ = await coordinator.setViewerEgressAuthorized(enabled, for: viewer.id)
                    }
                },
                onConfirmLegacyEgressUpgrade: { request in
                    await coordinator.confirmLegacyViewerEgressAuthorization(request)
                },
                onUpdateProjectWorkflowAuthorization: { allowsAll, projectIDs in
                    Task {
                        if allowsAll || !projectIDs.isEmpty {
                            _ = await coordinator.setViewerProjectWorkflowAuthorization(
                                allowsAllProjects: allowsAll,
                                allowedProjectIDs: projectIDs,
                                for: viewer.id
                            )
                        } else {
                            _ = await coordinator.revokeViewerProjectWorkflowAuthorization(for: viewer.id)
                        }
                    }
                },
                onReconnect: {
                    Task { await coordinator.connectedViewerManager?.reconnect(to: viewer.id) }
                },
                onUnpair: {
                    Task {
                        await pairingManager.unpair(deviceId: viewer.id)
                        await coordinator.connectedViewerManager?.disconnect(from: viewer.id)
                        await coordinator.hostEgressGateway.resetViewer(viewerID: viewer.id)
                    }
                }
            )
        }

        Button {
            Task {
                await pairingManager.generatePairingCode()
            }
        } label: {
            Label("Add Viewer", symbol: .plus)
        }
        .buttonStyle(.borderless)
        .padding(.top, 4)
    }

    private var unpairedView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pair your iPhone to monitor terminal sessions remotely.")
                .foregroundStyle(.secondary)

            Button {
                Task {
                    await pairingManager.generatePairingCode()
                }
            } label: {
                Label("Generate Pairing Code", symbol: .linkCircle)
            }
            .help("Generate Pairing Code")
            .buttonStyle(.borderedProminent)
        }
    }

    private func pairingCodeView(code: String, expiresAt: Date) -> some View {
        VStack(alignment: .center, spacing: 16) {
            Text("Enter this code on your iPhone:")
                .foregroundStyle(.secondary)

            // Large pairing code display
            HStack(spacing: 8) {
                ForEach(Array(code.enumerated()), id: \.offset) { _, char in
                    Text(String(char))
                        .font(.system(size: 32, weight: .bold, design: .monospaced))
                        .frame(width: 40, height: 50)
                        .background(Color.accentColor.opacity(0.1))
                        .cornerRadius(8)
                }
            }

            // Copy button
            Button {
                copyToClipboard(code)
            } label: {
                Label(showCopiedFeedback ? "Copied!" : "Copy Code", symbol: .docOnClipboard)
            }
            .help("Copy Code")
            .buttonStyle(.bordered)

            // Expiry countdown
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let remaining = expiresAt.timeIntervalSinceNow
                if remaining > 0 {
                    Text("Expires in \(formatTimeRemaining(remaining))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Code expired")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Button("Cancel") {
                pairingManager.cancelPairing()
            }
            .buttonStyle(.borderless)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    private func errorView(message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Symbols.exclamationmarkTriangle.image
                    .foregroundStyle(.red)
                Text(message)
                    .foregroundStyle(.red)
            }

            Button("Try Again") {
                Task {
                    await pairingManager.generatePairingCode()
                }
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Helpers

    private func copyToClipboard(_ text: String) {
        @Dependency(ClipboardClient.self) var clipboard
        clipboard.setString(text)

        showCopiedFeedback = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            showCopiedFeedback = false
        }
    }

    private func formatTimeRemaining(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%d:%02d", minutes, secs)
    }
}

// MARK: - Viewer Row

private struct ViewerRow: View {
    let viewer: PairedViewer
    let connection: ConnectedViewer?
    let projects: [WorkspaceProject]
    let onToggleEgressAuthorization: (Bool) -> Void
    let onConfirmLegacyEgressUpgrade: @MainActor (LegacyPairingConfirmationRequest) async -> LegacyEgressUpgradeResult
    let onUpdateProjectWorkflowAuthorization: (Bool, Set<UUID>) -> Void
    let onReconnect: () -> Void
    let onUnpair: () -> Void
    @State private var showUnpairConfirmation = false
    @State private var pendingLegacyConfirmation: LegacyPairingConfirmationRequest?
    @State private var legacyConfirmationError: String?

    private var liveEgressState: LiveEgressClientState {
        connection?.liveEgressClientState ?? .disconnected
    }

    private var canConfirmLegacyUpgrade: Bool {
        viewer.canConfirmLegacyEgressUpgrade(liveState: liveEgressState)
    }

    var body: some View {
        HStack(spacing: 12) {
            connectionIndicator
                .font(.title3)

            VStack(alignment: .leading, spacing: 2) {
                Text(viewer.displayName)
                    .font(.headline)

                Text("Paired \(viewer.pairedAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                egressCaption

                projectWorkflowCaption

                if let legacyConfirmationError {
                    Text(legacyConfirmationError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Spacer()

            connectionStatusText
                .font(.caption)
                .foregroundStyle(.secondary)

            Menu {
                if viewer.isEgressAuthorized || viewer.egressAuthorization != nil {
                    Button("Revoke Network Egress") {
                        legacyConfirmationError = nil
                        onToggleEgressAuthorization(false)
                    }
                    Divider()
                } else if viewer.isEligibleForEgressAuthorization {
                    Button("Allow Network Egress") {
                        legacyConfirmationError = nil
                        onToggleEgressAuthorization(true)
                    }
                    Divider()
                } else if canConfirmLegacyUpgrade {
                    Button("Allow Network Egress…") {
                        legacyConfirmationError = nil
                        pendingLegacyConfirmation = LegacyPairingConfirmationRequest(viewer: viewer, liveState: liveEgressState)
                    }
                    Divider()
                }
                if viewer.isEligibleForProjectWorkflowAuthorization {
                    Menu("Project Workflow Delegation") {
                        let auth = viewer.projectWorkflowAuthorization
                        let isAll = viewer.isProjectWorkflowAuthorizedForAnyProject && auth?.allowsAllProjects == true
                        Button {
                            onUpdateProjectWorkflowAuthorization(true, [])
                        } label: {
                            if isAll {
                                Label("Allow All Projects", symbol: .checkmark)
                            } else {
                                Text("Allow All Projects")
                            }
                        }
                        if !projects.isEmpty {
                            Divider()
                            ForEach(projects) { project in
                                let allowed = !isAll
                                    && viewer.isProjectWorkflowAuthorizedForAnyProject
                                    && auth?.allowedProjectIDs.contains(project.id) == true
                                Button {
                                    var next = (viewer.isProjectWorkflowAuthorizedForAnyProject && auth?.allowsAllProjects == false)
                                        ? (auth?.allowedProjectIDs ?? [])
                                        : Set<UUID>()
                                    if next.contains(project.id) {
                                        next.remove(project.id)
                                    } else {
                                        next.insert(project.id)
                                    }
                                    onUpdateProjectWorkflowAuthorization(false, next)
                                } label: {
                                    if allowed {
                                        Label(project.name, symbol: .checkmark)
                                    } else {
                                        Text(project.name)
                                    }
                                }
                            }
                        }
                        if viewer.projectWorkflowAuthorization != nil {
                            Divider()
                            Button("Revoke Delegation", role: .destructive) {
                                onUpdateProjectWorkflowAuthorization(false, [])
                            }
                        }
                    }
                    Divider()
                }
                Button("Reconnect", action: onReconnect)
                    .accessibilityIdentifier("viewer-reconnect")
                Button("Unpair…", role: .destructive) { showUnpairConfirmation = true }
            } label: {
                Symbols.ellipsisCircle.image
            }
            .help("Manage Viewer")
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.vertical, 4)
        .onChange(of: viewer.isEgressAuthorized) { _, authorized in
            if authorized {
                legacyConfirmationError = nil
            }
        }
        .onChange(of: liveEgressState) { _, updated in
            guard let pending = pendingLegacyConfirmation else { return }
            guard
                case let .connected(liveKey, liveKeyID, supportsEgressClient, liveEpoch) = updated,
                supportsEgressClient,
                viewer.canConfirmLegacyEgressUpgrade(liveState: updated),
                liveKey == pending.partnerPublicKey,
                liveKeyID == pending.partnerPublicKeyId,
                liveEpoch == pending.connectionEpoch
            else {
                pendingLegacyConfirmation = nil
                return
            }
        }
        .confirmationDialog("Unpair \(viewer.displayName)?", isPresented: $showUnpairConfirmation, titleVisibility: .visible) {
            Button("Unpair \(viewer.displayName)", role: .destructive, action: onUnpair)
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This disconnects \(viewer.displayName) and removes its pairing. A new pairing code will be needed to connect again.")
        }
        .confirmationDialog(
            "Allow Network Egress for \(pendingLegacyConfirmation?.displayName ?? viewer.displayName)?",
            isPresented: Binding(
                get: { pendingLegacyConfirmation != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingLegacyConfirmation = nil
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: pendingLegacyConfirmation
        ) { request in
            Button("Confirm & Allow Network Egress") {
                Task {
                    let result = await onConfirmLegacyEgressUpgrade(request)
                    switch result {
                    case .authorized:
                        legacyConfirmationError = nil
                    case let .rejected(rejection):
                        legacyConfirmationError = rejection.localizedMessage
                    }
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: { request in
            Text(
                "This pairing was created in an earlier version of CtrlX (paired \(request.pairedAt.formatted(date: .abbreviated, time: .omitted)), key ID \(request.partnerPublicKeyId)), so its origin cannot be verified automatically. Confirm that \"\(request.displayName)\" is your own Mac and not an App Review invitation before allowing it to tunnel HTTPS traffic through this Mac. This confirmation stays bound to its current key and resets if the key changes."
            )
        }
    }

    @ViewBuilder private var egressCaption: some View {
        if viewer.isEgressAuthorized {
            Label("Network Egress Authorized", symbol: .globe)
                .font(.caption)
                .foregroundStyle(.green)
        } else if viewer.pairingOrigin == .reviewInvitation {
            Text("Review invitation · Egress unavailable")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if viewer.supportsEgressClient == false {
            Text("This device does not support network egress")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if canConfirmLegacyUpgrade {
            Text("Legacy pairing · Confirmation required to enable network egress")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if viewer.pairingOrigin == nil, !viewer.isLegacyPairingConfirmed {
            if viewer.supportsEgressClient == true {
                Text("Legacy pairing · Connect from this Mac to confirm network egress")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Legacy pairing · Connect from an updated Mac viewer to enable network egress")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if viewer.supportsEgressClient == nil {
            Text("Connect from a Mac viewer to enable network egress")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var projectWorkflowCaption: some View {
        if viewer.isProjectWorkflowAuthorizedForAnyProject, let auth = viewer.projectWorkflowAuthorization {
            if auth.allowsAllProjects {
                Label("Project Workflows Authorized (All Projects)", symbol: .shield)
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                let names = auth.allowedProjectIDs.compactMap { id in
                    projects.first(where: { $0.id == id })?.name
                }.sorted()
                let summary = names.isEmpty
                    ? "\(auth.allowedProjectIDs.count) project(s)"
                    : names.joined(separator: ", ")
                Label("Project Workflows Authorized (\(summary))", symbol: .shield)
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        }
    }

    @ViewBuilder private var connectionIndicator: some View {
        if let connection {
            switch connection.state {
            case .connected where connection.isViewerConnected:
                Symbols.checkmarkCircleFill.image
                    .foregroundStyle(.green)
            case .connected:
                Symbols.circle.image
                    .foregroundStyle(.yellow)
            case .connecting,
                 .reconnecting:
                ProgressView()
                    .controlSize(.small)
            default:
                Symbols.circle.image
                    .foregroundStyle(.secondary)
            }
        } else {
            Symbols.circle.image
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var connectionStatusText: some View {
        if let connection {
            switch connection.state {
            case .connected where connection.isViewerConnected:
                Text("Connected")
                    .accessibilityLabel("Viewer connected")
            case .connected:
                Text("Waiting for viewer")
            case .connecting:
                Text("Connecting...")
            case let .reconnecting(attempt):
                Text("Reconnecting (\(attempt))")
            case let .error(message):
                Text(message)
                    .foregroundStyle(.red)
            case .disconnected:
                Text("Disconnected")
            }
        } else {
            Text("Not connected")
        }
    }
}

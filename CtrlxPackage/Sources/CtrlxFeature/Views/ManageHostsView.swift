#if os(iOS)
    import CtrlxCommon
    import CtrlxEncryption
    import Dependencies
    import Logging
    import SwiftUI

    /// View for managing paired hosts.
    ///
    /// Displays a list of paired hosts with connection status and allows
    /// adding new hosts or removing existing pairings.
    struct ManageHostsView: View {
        @Environment(IOSSettings.self) private var settings
        @Environment(ViewerConnectionManager.self) private var connectionManager

        private let logger = Logger(label: "com.jicezeng.ctrlx.managehosts")

        @State private var showPairingSheet = false
        @State private var hostToDelete: PairedHost?
        @State private var showDeleteConfirmation = false
        @State private var hostToEdit: PairedHost?

        var body: some View {
            List {
                // Paired hosts section
                Section {
                    if settings.pairedHosts.isEmpty {
                        Text("No hosts paired")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(settings.pairedHosts) { host in
                            HostRowView(
                                host: host,
                                connection: connectionManager.connection(for: host.id),
                                showUsername: settings.hasDuplicateHostName(for: host),
                                onReconnect: {
                                    guard let url = URL(string: settings.externalServerURL) else { return }
                                    Task {
                                        await connectionManager.reconnect(
                                            to: host, serverURL: url, deviceId: settings.deviceId, deviceName: settings.deviceName
                                        )
                                    }
                                },
                                onEdit: { hostToEdit = host }
                            )
                            .accessibilityIdentifier("host-row")
                            .accessibilityAction(named: "Delete") {
                                // E2E tests use this custom action to delete without the
                                // confirmation dialog (triggered via XCUITest runner).
                                Task { await removeHost(host) }
                            }
                        }
                        .onDelete { indexSet in
                            if let index = indexSet.first {
                                hostToDelete = settings.pairedHosts[index]
                                showDeleteConfirmation = true
                            }
                        }
                        .onMove(perform: moveHosts)
                    }
                } header: {
                    Text("Paired Hosts")
                } footer: {
                    Text("Tap to edit name. Use Edit to reorder or remove hosts.")
                }

                // Add host section
                Section {
                    Button {
                        showPairingSheet = true
                    } label: {
                        Label("Add Host", symbol: .plus)
                    }
                }
            }
            .navigationTitle("Manage Hosts")
            .toolbar {
                if settings.pairedHosts.count > 1 {
                    EditButton()
                        .accessibilityIdentifier("remote-host-order-edit-button")
                }
            }
            .sheet(isPresented: $showPairingSheet) {
                AddHostSheet()
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .sheet(item: $hostToEdit) { host in
                EditHostSheet(host: host)
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
            .confirmationDialog(
                "Remove Pairing",
                isPresented: $showDeleteConfirmation,
                presenting: hostToDelete
            ) { host in
                Button("Remove \(host.displayName)", role: .destructive) {
                    Task {
                        await removeHost(host)
                    }
                }
                Button("Cancel", role: .cancel) {
                    hostToDelete = nil
                }
            } message: { host in
                Text("This will remove the pairing with \(host.displayName). You can pair again using a new code from the host app.")
            }
        }

        private func moveHosts(fromOffsets source: IndexSet, toOffset destination: Int) {
            settings.moveHostPairings(fromOffsets: source, toOffset: destination)
        }

        private func removeHost(_ host: PairedHost) async {
            // Disconnect from this host
            await connectionManager.disconnect(from: host.id)

            // Notify relay server so it removes the pairing record and notifies the host (best effort)
            let server = settings.externalServerURL
            Task {
                do {
                    @Dependency(RelayAccessClient.self) var access
                    try await access.removePair(server, host.id, "viewer")
                } catch {
                    // Best effort — server will clean up stale pairings eventually
                    logger.debug("Failed to notify server of unpair: \(error)")
                }
            }

            // Delete encryption session key for this host
            @Dependency(SecretsService.self) var secrets
            try? await secrets.deleteSessionKey(host.id)

            // Remove from settings
            settings.removePairing(id: host.id)

            hostToDelete = nil
        }
    }

    // MARK: - Host Row View

    /// Row view displaying a paired host with connection status
    struct HostRowView: View {
        let host: PairedHost
        let connection: ViewerConnection?
        var showUsername = false
        let onReconnect: () -> Void
        let onEdit: () -> Void

        @State private var isRequestingUpdate = false
        @State private var isCheckingUpdate = false
        @State private var updateActionError: String?

        var body: some View {
            HStack(spacing: 12) {
                Button(action: onEdit) {
                    HStack(spacing: 12) {
                        // Host icon with connection indicator
                        ZStack(alignment: .bottomTrailing) {
                            Symbols.laptopcomputer.image
                                .font(.title2)
                                .foregroundStyle(.secondary)

                            Circle()
                                .fill(statusColor)
                                .frame(width: 10, height: 10)
                                .overlay(
                                    Circle()
                                        .stroke(Color(.systemBackground), lineWidth: 2)
                                )
                                .offset(x: 2, y: 2)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(host.displayName(showUsername: showUsername))
                                .font(.headline)

                            Text(statusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            updateStatus
                        }

                        Spacer()

                        Symbols.chevronRight.image
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isRequestingUpdate || isCheckingUpdate || appUpdate?.phase == .checking {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    HStack(spacing: 8) {
                        if let update = appUpdate, update.updateAvailable {
                            Button {
                                requestHostUpdate(update)
                            } label: {
                                Label("Update", symbol: .arrowDownCircle)
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .disabled(!update.canInstall)
                            .accessibilityLabel("Update Host to CtrlX \(update.latestDisplayVersion)")
                            .accessibilityIdentifier("host-update-button")
                        }

                        if supportsUpdateCheck {
                            Button {
                                checkHostUpdate()
                            } label: {
                                Symbols.arrowClockwise.image
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.bordered)
                            .disabled(!canCheckHostUpdate)
                            .accessibilityLabel("Check for Host Update")
                            .accessibilityIdentifier("host-update-check-button")
                        }
                    }
                }
            }
            .contextMenu {
                Button("Reconnect", action: onReconnect)
                    .accessibilityIdentifier("host-reconnect")
            }
            .padding(.vertical, 4)
        }

        @ViewBuilder private var updateStatus: some View {
            if let update = appUpdate {
                switch update.phase {
                case .available:
                    Text("CtrlX \(update.latestDisplayVersion) is available on the Host")
                        .font(.caption)
                        .foregroundStyle(.orange)
                case .installing:
                    Text("Installing CtrlX \(update.latestDisplayVersion)...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .upToDate:
                    Text("Host is up to date")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .failed:
                    Text("Host update check failed")
                        .font(.caption)
                        .foregroundStyle(.red)
                case .idle,
                     .checking:
                    EmptyView()
                }

                if let error = update.error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            if let updateActionError {
                Text(updateActionError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }

        private var supportsUpdateCheck: Bool {
            connection?.relayClient.hostSupportsCtrlXAppUpdateCheck == true
        }

        private var canCheckHostUpdate: Bool {
            guard
                let connection,
                connection.isHostConnected,
                connection.relayClient.hostSupportsCtrlXAppUpdateCheck,
                !isCheckingUpdate,
                !isRequestingUpdate
            else { return false }
            return appUpdate?.phase != .checking && appUpdate?.phase != .installing
        }

        private var appUpdate: CtrlXAppUpdateState? {
            guard
                let client = connection?.relayClient,
                client.hostSupportsCtrlXAppUpdate
            else { return nil }
            return client.ctrlXAppUpdateState
        }

        private func requestHostUpdate(_ update: CtrlXAppUpdateState) {
            guard
                let client = connection?.relayClient,
                let version = update.latestVersion,
                let build = update.latestBuild,
                !isRequestingUpdate
            else { return }

            isRequestingUpdate = true
            updateActionError = nil
            Task {
                let result = await client.sendCommand(
                    InstallCtrlXAppUpdate(version: version, build: build),
                    paneId: "",
                    timeout: InstallCtrlXAppUpdate.responseTimeout
                )
                if case let .failure(error) = result {
                    updateActionError = error.localizedDescription
                }
                isRequestingUpdate = false
            }
        }

        private func checkHostUpdate() {
            guard
                canCheckHostUpdate,
                let client = connection?.relayClient
            else { return }

            isCheckingUpdate = true
            updateActionError = nil
            Task {
                let result = await client.sendCommand(
                    CheckCtrlXAppUpdate(),
                    paneId: "",
                    timeout: CheckCtrlXAppUpdate.responseTimeout
                )
                if case let .failure(error) = result {
                    updateActionError = error.localizedDescription
                }
                isCheckingUpdate = false
            }
        }

        private var statusColor: Color {
            guard let connection else { return .gray }

            if connection.isHostConnected {
                return .green
            } else if connection.isRelayConnected {
                return .yellow
            } else if case .reconnecting = connection.state {
                return .orange
            } else {
                return .red
            }
        }

        private var statusText: String {
            guard let connection else { return "Not connected" }

            if connection.isHostConnected {
                return "Online"
            } else if connection.isRelayConnected {
                return "Waiting for host..."
            } else {
                return connection.state.statusText
            }
        }
    }

    // MARK: - Add Host Sheet

    /// Sheet for adding a new host pairing
    struct AddHostSheet: View {
        @Environment(\.dismiss) private var dismiss
        @Environment(IOSSettings.self) private var settings
        @Environment(ViewerConnectionManager.self) private var connectionManager

        var body: some View {
            NavigationStack {
                if let e2ee = connectionManager.pairingService {
                    PairingView { pairedHost in
                        // Add the new pairing
                        settings.addPairing(pairedHost)

                        // Connect to the new host
                        Task {
                            guard let serverURL = URL(string: settings.externalServerURL) else { return }
                            await connectionManager.connect(
                                to: pairedHost,
                                serverURL: serverURL,
                                deviceId: settings.deviceId,
                                deviceName: settings.deviceName
                            )
                        }

                        dismiss()
                    }
                    .e2eeService(e2ee)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") {
                                dismiss()
                            }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "Encryption Error",
                        image: Symbols.lockTriangleBadgeExclamationmark.rawValue,
                        description: Text("Unable to initialize encryption.")
                    )
                }
            }
        }
    }

    // MARK: - Edit Host Sheet

    /// Sheet for editing a host's custom name
    struct EditHostSheet: View {
        @Environment(\.dismiss) private var dismiss
        @Environment(IOSSettings.self) private var settings

        let host: PairedHost

        @State private var customName = ""

        var body: some View {
            NavigationStack {
                Form {
                    Section {
                        TextField("Custom Name", text: $customName, prompt: Text(host.hostName))
                    } header: {
                        Text("Display Name")
                    } footer: {
                        Text("Leave empty to use the default host name.")
                    }

                    Section {
                        LabeledContent("Host Name", value: host.hostName)
                        LabeledContent("Username", value: host.username)
                        LabeledContent("Paired", value: DateFormatters.relativeTime(for: host.pairedAt))
                    } header: {
                        Text("Host Info")
                    }
                }
                .navigationTitle("Edit Host")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            dismiss()
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            saveHost()
                            dismiss()
                        }
                    }
                }
                .onAppear {
                    customName = host.customName ?? ""
                }
            }
        }

        private func saveHost() {
            let trimmedName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
            let updatedHost = PairedHost(
                id: host.id,
                hostName: host.hostName,
                username: host.username,
                partnerPublicKey: host.partnerPublicKey,
                partnerPublicKeyId: host.partnerPublicKeyId,
                pairedAt: host.pairedAt,
                customName: trimmedName.isEmpty ? nil : trimmedName
            )
            settings.updatePairing(updatedHost)
        }
    }
#endif

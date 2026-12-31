import CtrlxServerCore
import CtrlxServerRuntime
import AppKit
import CtrlxCommon
import CtrlxEncryption
import CtrlxNetworking
import Dependencies
import Logging
import SwiftUI

/// Settings view for managing paired hosts (other hosts this host can view)
public struct RemoteHostsSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.e2eeService) private var e2eeService: E2EEService?

    /// This Mac's advertised device name (overridable in E2E for deterministic screenshots).
    @Dependency(DeviceNameClient.self) private var deviceNameClient

    @State private var showAddHostSheet = false
    @State private var hostToDelete: PairedHost?
    @State private var showDeleteConfirmation = false
    @State private var hostToEdit: PairedHost?

    public init() { }

    public var body: some View {
        Form {
            // Connection Status Section
            Section {
                connectionStatusRow
            } header: {
                Text("Connection Status")
            } footer: {
                Button("Relay Settings…") { settings.selectedSettingsTab = .relay }
            }

            .settingsAnchor(.connection)

            // Paired Hosts Section
            Section {
                pairedHostsContent
            } header: {
                Text("Paired Hosts")
            } footer: {
                Text("Connect to other Hosts to view their rooms.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            .settingsAnchor(.pairing)

            if !settings.pairedHosts.isEmpty {
                LocalEgressProxiesSection()
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 400, minHeight: 300)
        .navigationTitle("Remote Hosts")
        .sheet(isPresented: $showAddHostSheet) {
            AddHostSheet()
        }
        .sheet(item: $hostToEdit) { host in
            EditHostSheet(host: host)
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
            Text("This will remove the pairing with \(host.displayName). You can pair again using a new code from that host.")
        }
    }

    // MARK: - Connection Status Row

    @ViewBuilder private var connectionStatusRow: some View {
        let hostManager = coordinator.viewerConnectionManager
        let anyConnected = hostManager?.anyHostConnected ?? false
        let isConnecting = hostManager?.isConnecting ?? false

        HStack(spacing: 12) {
            if anyConnected {
                Symbols.wifi.image
                    .font(.title2)
                    .foregroundStyle(.green)
            } else if isConnecting {
                ProgressView()
                    .controlSize(.small)
            } else {
                Symbols.wifiSlash.image
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(anyConnected ? "Connected" : isConnecting ? "Connecting..." : "Disconnected")
                    .font(.headline)

                if
                    let connectedCount = hostManager?.activeConnections.filter({ $0.isHostConnected }).count,
                    connectedCount > 0 {
                    Text("\(connectedCount) host\(connectedCount == 1 ? "" : "s") online")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            connectionActionButton
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var connectionActionButton: some View {
        let hostManager = coordinator.viewerConnectionManager
        let anyConnected = hostManager?.anyHostConnected ?? false
        let isConnecting = hostManager?.isConnecting ?? false

        if anyConnected {
            Button("Disconnect") {
                Task {
                    await hostManager?.disconnectAll()
                }
            }
        } else if isConnecting {
            EmptyView()
        } else if settings.hasRemoteHosts {
            Button("Connect") {
                Task {
                    guard
                        let serverURL = URL(string: settings.externalServerURL),
                        let hostManager = coordinator.viewerConnectionManager
                    else { return }

                    await hostManager.connectAll(
                        pairedHosts: settings.pairedHosts,
                        serverURL: serverURL,
                        deviceId: settings.deviceId,
                        deviceName: deviceNameClient.current()
                    )
                }
            }
        }
    }

    // MARK: - Paired Hosts Content

    @ViewBuilder private var pairedHostsContent: some View {
        if settings.pairedHosts.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("No hosts paired")
                    .foregroundStyle(.secondary)

                Text("Get a pairing code from another host running CtrlX to connect.")
                    .foregroundStyle(.secondary)
                    .font(.caption)

                Button {
                    showAddHostSheet = true
                } label: {
                    Label("Add Host", symbol: .plus)
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            ForEach(settings.pairedHosts) { host in
                HostRow(
                    host: host,
                    connection: coordinator.viewerConnectionManager?.connection(for: host.id),
                    showUsername: settings.hasDuplicateHostName(for: host),
                    onReconnect: {
                        guard let url = URL(string: settings.externalServerURL) else { return }
                        Task {
                            await coordinator.viewerConnectionManager?.reconnect(
                                to: host, serverURL: url, deviceId: settings.deviceId, deviceName: deviceNameClient.current()
                            )
                        }
                    },
                    onEdit: {
                        hostToEdit = host
                    },
                    onDelete: {
                        hostToDelete = host
                        showDeleteConfirmation = true
                    }
                )
            }

            Button {
                showAddHostSheet = true
            } label: {
                Label("Add Host", symbol: .plus)
            }
            .buttonStyle(.borderless)
            .padding(.top, 4)
        }
    }

    // MARK: - Actions

    private func removeHost(_ host: PairedHost) async {
        // Disconnect from this host
        await coordinator.viewerConnectionManager?.disconnect(from: host.id)

        let server = settings.externalServerURL
        Task {
            @Dependency(RelayAccessClient.self) var access
            do { try await access.removePair(server, host.id, "viewer") }
            catch { Logger(label: "ctrlx.remote-hosts").debug("Server unpair failed: \(error)") }
        }

        // Preserve any active remote Workflow drafts (including single-Agent popovers)
        // before clearing remote rooms and removing the Host pairing.
        let remainingRoutes = Set(["local"] + settings.pairedHosts.map(\.id).filter { $0 != host.id })
        coordinator.reconcileRemovedWorkflowHosts(availableRoutes: remainingRoutes, fallbackRoute: "local")

        // Clear cached session data for this host
        coordinator.remoteRoomStore?.clearRooms(for: host.id)

        // Remove from settings
        settings.removeHostPairing(id: host.id)
        await coordinator.localEgressProxyManager.handleHostUnpaired(host.id)

        hostToDelete = nil
    }
}

// MARK: - Host Row

private struct HostRow: View {
    let host: PairedHost
    let connection: ViewerConnection?
    var showUsername = false
    let onReconnect: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    @State private var isRequestingUpdate = false
    @State private var isCheckingUpdate = false
    @State private var updateActionError: String?

    var body: some View {
        HStack(spacing: 12) {
            connectionIndicator
                .font(.title3)

            VStack(alignment: .leading, spacing: 2) {
                Text(host.displayName(showUsername: showUsername))
                    .font(.headline)

                Text("Paired \(host.pairedAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                updateStatus
            }

            Spacer()

            connectionStatusText
                .font(.caption)
                .foregroundStyle(.secondary)

            if isRequestingUpdate || isCheckingUpdate || appUpdate?.phase == .checking {
                ProgressView()
                    .controlSize(.small)
            }

            Menu {
                Button("Reconnect", action: onReconnect)
                    .accessibilityIdentifier("host-reconnect")
                Button("Edit Name", action: onEdit)
                if supportsUpdateCheck {
                    Button {
                        checkHostUpdate()
                    } label: {
                        Label(isCheckingUpdate ? "Checking for Host Update..." : "Check for Host Update...", symbol: .arrowClockwise)
                    }
                    .disabled(!canCheckHostUpdate)
                    .accessibilityIdentifier("host-check-update-button")
                }
                if let update = appUpdate, update.updateAvailable {
                    Button(isRequestingUpdate ? "Requesting Update..." : "Update Host to \(update.latestDisplayVersion)") {
                        requestHostUpdate(update)
                    }
                    .disabled(!update.canInstall || isRequestingUpdate)
                }
                Divider()
                Button("Unpair", role: .destructive, action: onDelete)
            } label: {
                Symbols.ellipsisCircle.image
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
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

    @ViewBuilder private var connectionIndicator: some View {
        if let connection, connection.hostSubscriptionInactive {
            Symbols.exclamationmarkTriangle.image
                .foregroundStyle(.orange)
        } else if let connection {
            switch connection.state {
            case .connected where connection.isHostConnected:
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
        if let connection, connection.hostSubscriptionInactive {
            Text("Host's subscription expired")
                .foregroundStyle(.orange)
        } else if let connection {
            switch connection.state {
            case .connected where connection.isHostConnected:
                Text("Connected")
                    .accessibilityLabel("Host connected")
            case .connected:
                Text("Waiting for host")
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

// MARK: - Add Host Sheet

private struct AddHostSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator
    @Environment(\.e2eeService) private var e2eeService: E2EEService?

    /// This Mac's advertised device name (overridable in E2E for deterministic screenshots).
    @Dependency(DeviceNameClient.self) private var deviceNameClient

    @State private var pairingCode = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 20) {
            Text("Add Host")
                .font(.headline)

            Text("Enter a 6-letter pairing code or paste a review invitation from the Host.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            TextField("Pairing Code or Review Invitation", text: $pairingCode)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .multilineTextAlignment(.center)
                .font(.system(size: pairingCode.count > 6 ? 14 : 24, weight: .bold, design: .monospaced))
                .onChange(of: pairingCode) { _, newValue in
                    let filtered = newValue.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    if filtered != newValue {
                        pairingCode = filtered
                    }
                    if errorMessage != nil {
                        errorMessage = nil
                    }
                }

            if isSubmitting {
                ProgressView("Pairing...")
                    .controlSize(.small)
            }

            if let error = errorMessage {
                Text(error)
                    .foregroundStyle(.red)
                    .font(.caption)
            }

            HStack(spacing: 12) {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Connect") {
                    Task {
                        await submitPairingCode()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(normalizedPairingCode == nil || isSubmitting)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 350)
    }

    private var normalizedPairingCode: String? {
        let code = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if code.count == 6, code.allSatisfy({ $0.isASCII && $0.isLetter }) {
            return code
        }
        return ReviewInvitation.token(from: code)
    }

    private func submitPairingCode() async {
        guard let code = normalizedPairingCode, !isSubmitting else { return }

        isSubmitting = true
        errorMessage = nil

        do {
            let response = try await completePairing(code: code)

            switch response {
            case let .paired(info):
                let pairedHost = PairedHost(
                    id: info.pairId,
                    hostName: info.partnerDeviceName,
                    username: info.partnerUsername,
                    partnerPublicKey: info.partnerPublicKey,
                    partnerPublicKeyId: info.partnerPublicKeyId,
                    pairedAt: Date()
                )
                settings.addHostPairing(pairedHost)
                await coordinator.connectToNewlyPairedHost(pairedHost)
                dismiss()
            case .registered:
                errorMessage = "Unexpected response from server"
                pairingCode = ""
            case let .error(errorInfo):
                errorMessage = errorInfo.message
                pairingCode = ""
            }
        } catch {
            errorMessage = "Network error: \(error.localizedDescription)"
            pairingCode = ""
        }

        isSubmitting = false
    }

    private func completePairing(code: String) async throws -> PairingResponse {
        let serverURL = settings.externalServerURL.httpURL
        if ReviewInvitation.token(from: code) != nil {
            try RelayCredentials.requireSecureTransport(serverURL)
        }
        guard let url = URL(string: "\(serverURL)/api/pairing/complete") else {
            throw HostPairingError.invalidURL
        }

        guard let e2eeService else {
            throw HostPairingError.encryptionNotAvailable
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let completion = PairingCompletion(
            pairingCode: code,
            deviceId: settings.deviceId,
            deviceName: deviceNameClient.current(),
            publicKey: e2eeService.publicKey.base64EncodedString(),
            publicKeyId: e2eeService.keyId
        )

        request.httpBody = try JSONEncoder().encode(completion)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw HostPairingError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            throw HostPairingError.serverError(statusCode: httpResponse.statusCode)
        }

        let result = try JSONDecoder().decode(PairingResponse.self, from: data)
        if case let .paired(info) = result, let token = info.relayCredential {
            @Dependency(RelayCredentials.self) var credentials
            try await credentials.save(token, serverURL, info.pairId, "viewer")
        }
        return result
    }
}

// MARK: - Host Pairing Errors

private enum HostPairingError: LocalizedError {
    case invalidURL
    case invalidResponse
    case serverError(statusCode: Int)
    case encryptionNotAvailable

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            "Invalid server URL"
        case .invalidResponse:
            "Invalid server response"
        case let .serverError(statusCode):
            "Server error (status \(statusCode))"
        case .encryptionNotAvailable:
            "Encryption service not available"
        }
    }
}

// MARK: - Edit Host Sheet

private struct EditHostSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings

    let host: PairedHost

    @State private var customName = ""

    var body: some View {
        VStack(spacing: 20) {
            Text("Edit Host")
                .font(.headline)

            Form {
                TextField("Custom Name", text: $customName, prompt: Text(host.hostName))

                LabeledContent("Host Name", value: host.hostName)
                LabeledContent("Username", value: host.username)
                LabeledContent("Paired", value: host.pairedAt.formatted(date: .abbreviated, time: .shortened))
            }
            .formStyle(.grouped)

            HStack(spacing: 12) {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Save") {
                    saveHost()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 350)
        .onAppear {
            customName = host.customName ?? ""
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
        settings.updateHostPairing(updatedHost)
    }
}

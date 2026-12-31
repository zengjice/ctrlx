import CtrlxServerCore
import CtrlxServerRuntime
import CtrlxCommon
import CtrlxNetworking
import Dependencies
import SwiftUI

/// Host A Settings section (embedded in `RemoteAccessSettingsView`) for configuring
/// outbound domain allowlist, upstream proxy mode, and explicit upstream trust.
struct EgressGatewaySettingsSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator

    @State private var newDomainText = ""
    @State private var domainValidationError: String?
    @State private var explicitProxyDraft = ""
    @State private var explicitProxyValidationError: String?
    @State private var detectedAutomaticRoute: EgressResolvedRoute = .direct

    var body: some View {
        @Bindable var settings = settings

        Section {
            Picker("Outbound Route", selection: Binding(
                get: { settings.egressGatewayPolicy.upstreamMode },
                set: { newMode in
                    settings.egressGatewayPolicy.upstreamMode = newMode
                    if newMode != .explicitProxy {
                        explicitProxyValidationError = nil
                        explicitProxyDraft = settings.egressGatewayPolicy.explicitUpstreamProxyURL
                    }
                    syncPolicy()
                }
            )) {
                ForEach(EgressUpstreamMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            if settings.egressGatewayPolicy.upstreamMode == .explicitProxy {
                HStack {
                    TextField(
                        "Upstream Proxy URL",
                        text: $explicitProxyDraft,
                        prompt: Text("http://127.0.0.1:6152 or socks5://127.0.0.1:6153")
                    )
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { applyExplicitProxyDraft() }

                    Button("Apply", action: applyExplicitProxyDraft)
                        .controlSize(.small)
                        .disabled(
                            explicitProxyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                == settings.egressGatewayPolicy.explicitUpstreamProxyURL
                        )
                }

                if let explicitProxyValidationError {
                    Text(explicitProxyValidationError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } else if settings.egressGatewayPolicy.upstreamMode == .automatic {
                automaticRouteStatusRow
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Built-in LLM & Health Domains (Port 443)")
                    .font(.caption.weight(.medium))
                Text(EgressDomainValidator.presetDomainRules.joined(separator: ", "))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Custom Allowed Domains")
                    .font(.caption.weight(.medium))

                HStack {
                    TextField("example.com or *.example.com", text: $newDomainText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addCustomDomain() }
                    Button("Add", action: addCustomDomain)
                        .disabled(newDomainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let domainValidationError {
                    Text(domainValidationError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                if !settings.egressGatewayPolicy.customAllowedDomains.isEmpty {
                    ForEach(settings.egressGatewayPolicy.customAllowedDomains, id: \.self) { rule in
                        HStack {
                            Text(rule)
                                .font(.caption.monospaced())
                            Spacer()
                            Button(role: .destructive) {
                                removeCustomDomain(rule)
                            } label: {
                                Symbols.trash.image
                            }
                            .buttonStyle(.borderless)
                            .help("Remove \(rule)")
                        }
                    }
                }
            }

            Toggle(
                "Allow all public domains (port 443)",
                isOn: Binding(
                    get: { settings.egressGatewayPolicy.allowAllPublicDomains },
                    set: { newValue in
                        settings.egressGatewayPolicy.allowAllPublicDomains = newValue
                        syncPolicy()
                    }
                )
            )

            if settings.egressGatewayPolicy.allowAllPublicDomains {
                upstreamTrustRow
            }
        } header: {
            Text("Network Egress Gateway")
        } footer: {
            Text("Only authorized Mac pairings (new standard pairings, or legacy pairings explicitly confirmed in Paired Viewers while connected) may tunnel HTTPS traffic through this Mac. Review invitations are never eligible, and raw IPs, local domains, private/Fake-IP direct targets, and self-Relay loops are always blocked.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .settingsAnchor(.egressGateway)
        .onAppear {
            explicitProxyDraft = settings.egressGatewayPolicy.explicitUpstreamProxyURL
        }
        .onChange(of: settings.egressGatewayPolicy.explicitUpstreamProxyURL) { _, updated in
            if explicitProxyDraft != updated, explicitProxyValidationError == nil {
                explicitProxyDraft = updated
            }
        }
        .task(id: settings.egressGatewayPolicy.upstreamMode) {
            refreshAutomaticRoute()
        }
    }

    @ViewBuilder private var automaticRouteStatusRow: some View {
        switch detectedAutomaticRoute {
        case .direct:
            LabeledContent("Detected Route") {
                Text("Direct (DNS + SSRF/Fake-IP check)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .upstreamProxy(endpoint):
            LabeledContent("Detected System Proxy") {
                Text(endpoint.fingerprint)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        case let .rejected(reason):
            LabeledContent("Detected Route") {
                Text("Blocked (\(reason.rawValue))")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder private var upstreamTrustRow: some View {
        if let activeUpstream = currentActiveUpstreamEndpoint {
            let isTrusted = settings.egressGatewayPolicy.trustedUpstreamFingerprint == activeUpstream.fingerprint
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if isTrusted {
                        Label("Trusted upstream: \(activeUpstream.fingerprint)", symbol: .checkmarkCircleFill)
                            .font(.caption)
                            .foregroundStyle(.green)
                        Spacer()
                        Button("Revoke Trust", role: .destructive) {
                            settings.egressGatewayPolicy.trustedUpstreamFingerprint = nil
                            syncPolicy()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    } else {
                        Label("Trust required for non-allowlist domains via \(activeUpstream.fingerprint)", symbol: .exclamationmarkTriangle)
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Trust Upstream") {
                            settings.egressGatewayPolicy.trustedUpstreamFingerprint = activeUpstream.fingerprint
                            syncPolicy()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                Text("When forwarding through an upstream proxy (such as Surge), DNS resolves at the upstream. Confirm trust so the upstream enforces private-network filtering; changing the upstream requires re-confirmation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("Direct mode validates all resolved IPs and blocks private, loopback, link-local, and Surge Fake-IP (198.18.0.0/15) addresses.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var currentActiveUpstreamEndpoint: EgressUpstreamEndpoint? {
        switch settings.egressGatewayPolicy.upstreamMode {
        case .direct:
            return nil
        case .explicitProxy:
            return settings.egressGatewayPolicy.parsedExplicitUpstream
        case .automatic:
            if case let .upstreamProxy(endpoint) = detectedAutomaticRoute {
                return endpoint
            }
            return nil
        }
    }

    private func refreshAutomaticRoute() {
        detectedAutomaticRoute = EgressSystemProxyResolver.detectAutomaticUpstream(
            localEgressPorts: coordinator.localEgressProxyManager.activeLocalPorts
        )
    }

    private func applyExplicitProxyDraft() {
        let trimmed = explicitProxyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            explicitProxyValidationError = nil
            if !settings.egressGatewayPolicy.explicitUpstreamProxyURL.isEmpty {
                settings.egressGatewayPolicy.explicitUpstreamProxyURL = ""
                settings.egressGatewayPolicy.trustedUpstreamFingerprint = nil
                syncPolicy()
            }
            return
        }
        guard let endpoint = EgressUpstreamEndpoint.parse(trimmed) else {
            explicitProxyValidationError = "Use http://host:port or socks5://host:port without credentials or path."
            return
        }
        explicitProxyValidationError = nil
        let oldFingerprint = settings.egressGatewayPolicy.parsedExplicitUpstream?.fingerprint
        settings.egressGatewayPolicy.explicitUpstreamProxyURL = endpoint.fingerprint
        explicitProxyDraft = endpoint.fingerprint
        if oldFingerprint != endpoint.fingerprint {
            settings.egressGatewayPolicy.trustedUpstreamFingerprint = nil
        }
        syncPolicy()
    }

    private func addCustomDomain() {
        guard let normalized = EgressDomainValidator.normalizeDomainRule(newDomainText) else {
            domainValidationError = "Enter a valid domain (e.g. api.example.com or *.example.com)."
            return
        }
        domainValidationError = nil
        if !settings.egressGatewayPolicy.customAllowedDomains.contains(normalized) {
            settings.egressGatewayPolicy.customAllowedDomains.append(normalized)
            syncPolicy()
        }
        newDomainText = ""
    }

    private func removeCustomDomain(_ rule: String) {
        settings.egressGatewayPolicy.customAllowedDomains.removeAll { $0 == rule }
        syncPolicy()
    }

    private func syncPolicy() {
        Task { await coordinator.syncHostEgressGatewayPolicy() }
    }
}

/// Host B Settings section (embedded in `RemoteHostsSettingsView`) for managing
/// per-remote-Host fixed-port local HTTP CONNECT / SOCKS5 proxies for Surge.
struct LocalEgressProxiesSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator

    var body: some View {
        Section {
            ForEach(settings.pairedHosts) { host in
                LocalEgressHostRow(host: host)
            }
        } header: {
            Text("Local Egress Proxies")
        } footer: {
            Text("Exposes a localhost fixed port per remote Host supporting both HTTP CONNECT and SOCKS5 (domain mode) on the same port. Paste the generated line into Surge [Proxy] and keep CtrlX / Relay bypassed from the proxy to avoid loops.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .settingsAnchor(.localEgressProxy)
    }
}

/// Value-type port draft state used by `LocalEgressHostRow` (and unit tests) so
/// toggling OFF always discards stale/conflicting unapplied edits (Review #9).
struct LocalEgressPortDraftState: Equatable {
    var draft = ""
    var hasEditedDraft = false
    var validationError: String?

    var parsedDraftPort: UInt16? {
        guard
            let value = Int(draft.trimmingCharacters(in: .whitespacesAndNewlines)),
            value >= 1_024,
            value <= Int(UInt16.max)
        else { return nil }
        return UInt16(value)
    }

    mutating func syncIfUninitialized(activePort: UInt16) {
        if draft.isEmpty {
            draft = "\(activePort)"
        }
    }

    mutating func syncActivePort(_ newPort: UInt16, isEnabled: Bool) {
        if !isEnabled, !hasEditedDraft {
            draft = "\(newPort)"
        }
    }

    mutating func editDraft(_ value: String) {
        draft = value
        hasEditedDraft = true
    }

    @MainActor
    mutating func setEnabled(_ enabled: Bool, hostID: String, activePort: UInt16, settings: AppSettings) -> Bool {
        if enabled {
            let resolvedPort: UInt16
            if hasEditedDraft, let manualPort = parsedDraftPort {
                if let conflict = settings.conflictingLocalEgressHostID(forPort: manualPort, excluding: hostID) {
                    let name = settings.getHostPairing(id: conflict)?.displayName ?? conflict
                    validationError = "Port \(manualPort) is already used by \(name)."
                    return false
                }
                resolvedPort = manualPort
            } else {
                resolvedPort = settings.suggestedLocalEgressPort(for: hostID)
                draft = "\(resolvedPort)"
                hasEditedDraft = false
            }
            validationError = nil
            settings.setLocalEgressProxyConfig(
                LocalEgressProxyConfig(enabled: true, port: resolvedPort),
                for: hostID
            )
            return true
        } else {
            // Discard unapplied port draft when turning off so a prior conflicting
            // input can never wedge subsequent re-enabling (Review #9).
            validationError = nil
            hasEditedDraft = false
            draft = "\(activePort)"
            settings.setLocalEgressProxyConfig(
                LocalEgressProxyConfig(enabled: false, port: activePort),
                for: hostID
            )
            return true
        }
    }

    @MainActor
    mutating func applyDraft(hostID: String, settings: AppSettings) -> Bool {
        guard let port = parsedDraftPort else {
            validationError = "Port must be between 1024 and 65535."
            return false
        }
        if let conflict = settings.conflictingLocalEgressHostID(forPort: port, excluding: hostID) {
            let name = settings.getHostPairing(id: conflict)?.displayName ?? conflict
            validationError = "Port \(port) is already used by \(name)."
            return false
        }
        validationError = nil
        hasEditedDraft = false
        settings.setLocalEgressProxyConfig(LocalEgressProxyConfig(enabled: true, port: port), for: hostID)
        return true
    }
}

private struct LocalEgressHostRow: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppCoordinator.self) private var coordinator

    let host: PairedHost

    @State private var portState = LocalEgressPortDraftState()
    @State private var selectedProtocol: LocalEgressProxyManager.SurgeNodeProtocol = .http
    @State private var feedbackMessage: String?
    @State private var actionError: String?

    var body: some View {
        let manager = coordinator.localEgressProxyManager
        let status = manager.status(for: host.id)
        let config = settings.localEgressProxyConfig(for: host.id)
        let isEnabled = config?.enabled == true
        let activePort = config?.port ?? settings.suggestedLocalEgressPort(for: host.id)

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle(isOn: Binding(
                    get: { isEnabled },
                    set: { enabled in
                        if portState.setEnabled(enabled, hostID: host.id, activePort: activePort, settings: settings) {
                            Task { await manager.reconcileAll() }
                        }
                    }
                )) {
                    Text(host.displayName)
                        .font(.headline)
                }

                Spacer()

                statusBadge(status: status, isEnabled: isEnabled)
            }

            if isEnabled {
                HStack(spacing: 8) {
                    Text("127.0.0.1:")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    TextField("Port", text: Binding(
                        get: { portState.draft },
                        set: { portState.editDraft($0) }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.caption.monospaced())
                    .frame(width: 74)
                    .onSubmit { applyPortDraft() }
                    Button("Apply Port") { applyPortDraft() }
                        .controlSize(.small)
                        .disabled(portState.parsedDraftPort == nil || portState.parsedDraftPort == activePort)

                    Spacer()

                    Picker("", selection: $selectedProtocol) {
                        ForEach(LocalEgressProxyManager.SurgeNodeProtocol.allCases) { proto in
                            Text(proto.displayName).tag(proto)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 132)
                }

                HStack(spacing: 8) {
                    Button {
                        copySurgeLine(port: activePort)
                    } label: {
                        Label("Copy Surge Node", symbol: .docOnClipboard)
                    }
                    .controlSize(.small)

                    Button("Copy Surge Rules") {
                        copySurgeRules(port: activePort)
                    }
                    .controlSize(.small)

                    Button {
                        regeneratePassword()
                    } label: {
                        Label("Rotate Token", symbol: .arrowClockwise)
                    }
                    .controlSize(.small)
                }

                if let actionError {
                    Text(actionError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if let feedbackMessage {
                    Text(feedbackMessage)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }

            if let portValidationError = portState.validationError {
                Text(portValidationError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let error = status.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
        .onAppear {
            portState.syncIfUninitialized(activePort: activePort)
        }
        .onChange(of: activePort) { _, newPort in
            portState.syncActivePort(newPort, isEnabled: isEnabled)
        }
    }

    @ViewBuilder
    private func statusBadge(status: LocalEgressProxyStatus, isEnabled: Bool) -> some View {
        if !isEnabled {
            Text("Off")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if !status.isListening {
            Text("Not listening")
                .font(.caption)
                .foregroundStyle(.red)
        } else if !status.isRemoteConnected {
            Text("Host offline (503)")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if !status.hostSupportsGateway {
            Text("Host update required")
                .font(.caption)
                .foregroundStyle(.orange)
        } else if !status.hostAuthorized {
            Text("Awaiting Host authorization")
                .font(.caption)
                .foregroundStyle(.orange)
        } else {
            Label("Ready :\(status.boundPort ?? 0)", symbol: .checkmarkCircleFill)
                .font(.caption)
                .foregroundStyle(.green)
        }
    }

    private func applyPortDraft() {
        if portState.applyDraft(hostID: host.id, settings: settings) {
            Task { await coordinator.localEgressProxyManager.reconcileAll() }
        }
    }

    private func copySurgeLine(port: UInt16) {
        actionError = nil
        Task {
            do {
                let line = try await coordinator.localEgressProxyManager.surgeProxyLine(
                    for: host,
                    port: port,
                    protocol: selectedProtocol
                )
                @Dependency(ClipboardClient.self) var clipboard
                clipboard.setString(line)
                showFeedback("Copied Surge \(selectedProtocol.displayName) node line.")
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func copySurgeRules(port: UInt16) {
        let nodeName = coordinator.localEgressProxyManager.surgeNodeName(for: host, port: port)
        let snippet = coordinator.localEgressProxyManager.surgeRecommendedRulesSnippet(
            nodeName: nodeName,
            relayServerURL: settings.externalServerURL
        )
        @Dependency(ClipboardClient.self) var clipboard
        clipboard.setString(snippet)
        showFeedback("Copied recommended anti-loop & QUIC Surge rules.")
    }

    private func regeneratePassword() {
        actionError = nil
        Task {
            do {
                _ = try await coordinator.localEgressProxyManager.regeneratePassword(for: host.id)
                showFeedback("Rotated token. Update your Surge [Proxy] line.")
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func showFeedback(_ message: String) {
        feedbackMessage = message
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if feedbackMessage == message {
                feedbackMessage = nil
            }
        }
    }
}

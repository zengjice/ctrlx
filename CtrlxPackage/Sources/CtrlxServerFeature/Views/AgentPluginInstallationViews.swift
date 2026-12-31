#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxServerRuntime
    import CtrlxCommon
    import CtrlxPluginProtocol
    import SwiftUI

    struct AgentPluginUpdateBanner: View {
        @Environment(AppCoordinator.self) private var coordinator
        @Environment(AppSettings.self) private var settings
        @Environment(\.openSettings) private var openSettings

        var body: some View {
            if let installations = coordinator.agentPluginInstallations {
                AgentPluginUpdateBannerContent(
                    installations: installations,
                    displayName: { id in
                        coordinator.agentPluginList().first { $0.id == id }?.name ?? id
                    },
                    openPluginSettings: { pluginID in
                        coordinator.agentSettingsSelection = pluginID
                        settings.selectedSettingsTab = .agents
                        openSettings()
                    }
                )
            }
        }
    }

    struct AgentPluginUpdateBannerContent: View {
        let installations: AgentPluginInstallations
        let displayName: (String) -> String
        let openPluginSettings: (String) -> Void

        private var pendingUpdates: [AgentPluginLocation] {
            installations.updates
        }

        private var activeUpdates: [AgentPluginActiveUpdate] {
            installations.activeUpdates
        }

        private var failedOutcomes: [(location: AgentPluginLocation, message: String)] {
            installations.bannerOutcomeItems.compactMap { item in
                guard case let .failed(_, message) = item.outcome else { return nil }
                return (item.location, message)
            }
        }

        private var succeededOutcomes: [(location: AgentPluginLocation, installedVersion: String?)] {
            installations.bannerOutcomeItems.compactMap { item in
                guard case let .succeeded(version) = item.outcome else { return nil }
                return (item.location, version)
            }
        }

        private var hasVisibleRows: Bool {
            !pendingUpdates.isEmpty || !activeUpdates.isEmpty || !failedOutcomes.isEmpty || !succeededOutcomes.isEmpty
        }

        var body: some View {
            if hasVisibleRows {
                VStack(spacing: 0) {
                    if let location = pendingUpdates.first {
                        pendingUpdateRow(location, remainingCount: pendingUpdates.count - 1)
                    }
                    if !activeUpdates.isEmpty {
                        if !pendingUpdates.isEmpty {
                            Divider()
                        }
                        activeUpdatesRow
                    }
                    ForEach(Array(failedOutcomes.enumerated()), id: \.element.location) { index, item in
                        if index > 0 || !pendingUpdates.isEmpty || !activeUpdates.isEmpty {
                            Divider()
                        }
                        failedOutcomeRow(location: item.location, message: item.message)
                    }
                    if !succeededOutcomes.isEmpty {
                        if !pendingUpdates.isEmpty || !activeUpdates.isEmpty || !failedOutcomes.isEmpty {
                            Divider()
                        }
                        succeededOutcomeRow
                    }
                }
                .font(.callout)
                .background(.bar)
                .accessibilityIdentifier("agentPluginUpdateBanner")
            }
        }

        private func pendingUpdateRow(_ location: AgentPluginLocation, remainingCount: Int) -> some View {
            let state = installations.installation(for: location)
            let canUpdate = state.bundledVersion != nil && state.status != .agentUnavailable
            let isChecking = installations.isBusy(location)
            return HStack(spacing: 8) {
                Label("A newer CtrlX plugin is available for \(targetLabel(location)).", symbol: .infoCircle)
                if remainingCount > 0 {
                    Text("+\(remainingCount) more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if isChecking {
                    ProgressView().controlSize(.small)
                    Text("Checking…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if canUpdate {
                    Button("Update") {
                        installations.startUpdate(location, fromBanner: true)
                    }
                    .disabled(isChecking)
                    .accessibilityIdentifier("agentPluginUpdateBannerUpdate")
                    Button("Settings…") {
                        openPluginSettings(location.pluginID)
                    }
                } else {
                    Button("Review in Settings…") {
                        openPluginSettings(location.pluginID)
                        installations.dismiss(location)
                    }
                }
                Button("Dismiss") {
                    installations.dismiss(location)
                }
                .accessibilityIdentifier("agentPluginUpdateBannerDismiss")
            }
            .padding(10)
        }

        private var activeUpdatesRow: some View {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                if activeUpdates.count == 1, let active = activeUpdates.first {
                    Text("Updating CtrlX plugin for \(targetLabel(active.location))…")
                    if let phase = active.phase, !phase.isEmpty, phase != "Updating CtrlX plugin…" {
                        Text(phase)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    let names = activeUpdates.map { targetLabel($0.location) }.joined(separator: ", ")
                    Text("Updating \(activeUpdates.count) CtrlX plugins in background: \(names)…")
                }
                Spacer()
                if let first = activeUpdates.first {
                    Button("Settings…") {
                        openPluginSettings(first.location.pluginID)
                    }
                }
            }
            .padding(10)
            .accessibilityIdentifier("agentPluginUpdateBannerProgress")
        }

        private func failedOutcomeRow(location: AgentPluginLocation, message: String) -> some View {
            let state = installations.installation(for: location)
            let canRetry = !installations.isBusy(location) && state.bundledVersion != nil && state.status != .agentUnavailable
            return HStack(spacing: 8) {
                Label("CtrlX plugin update failed for \(targetLabel(location)): \(message)", symbol: .exclamationmarkTriangle)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                Spacer()
                if canRetry {
                    Button("Retry") {
                        installations.startUpdate(location, fromBanner: true)
                    }
                    .accessibilityIdentifier("agentPluginUpdateBannerRetry-\(location.pluginID)-\(location.configRoot ?? "default")")
                }
                Button("Review in Settings…") {
                    openPluginSettings(location.pluginID)
                    installations.dismissBannerOutcome(location)
                }
                Button("Dismiss") {
                    installations.dismissBannerOutcome(location)
                }
            }
            .padding(10)
            .accessibilityIdentifier("agentPluginUpdateBannerFailure-\(location.pluginID)-\(location.configRoot ?? "default")")
        }

        private var succeededOutcomeRow: some View {
            HStack(spacing: 8) {
                if succeededOutcomes.count == 1, let item = succeededOutcomes.first {
                    let label = targetLabel(item.location)
                    if item.location.pluginID == "codex" {
                        Label("Updated CtrlX plugin for \(label). New sessions trust hooks automatically; run /hooks in existing sessions if prompted.", symbol: .checkmarkCircle)
                            .foregroundStyle(.green)
                    } else {
                        Label("Updated CtrlX plugin for \(label). Restart running sessions to load the updated plugin.", symbol: .checkmarkCircle)
                            .foregroundStyle(.green)
                    }
                } else {
                    let names = succeededOutcomes.map { targetLabel($0.location) }.joined(separator: ", ")
                    Label("Updated \(succeededOutcomes.count) CtrlX plugins (\(names)). Restart running sessions to load updated plugins.", symbol: .checkmarkCircle)
                        .foregroundStyle(.green)
                }
                Spacer()
                Button("Dismiss") {
                    installations.dismissSucceededBannerOutcomes()
                }
                .accessibilityIdentifier("agentPluginUpdateBannerDismissSuccess")
            }
            .padding(10)
            .accessibilityIdentifier("agentPluginUpdateBannerSuccess")
        }

        private func targetLabel(_ location: AgentPluginLocation) -> String {
            let name = displayName(location.pluginID)
            guard !location.isDefaultLocation, let root = location.configRoot else { return name }
            let shortened = (root as NSString).abbreviatingWithTildeInPath
            return "\(name) (\(shortened))"
        }
    }

    struct BundledAgentPluginRow: View {
        let installations: AgentPluginInstallations
        let location: AgentPluginLocation
        let folderPath: String
        let agentName: String
        let onRemove: (() -> Void)?

        private var state: AgentPluginInstallation {
            installations.installation(for: location)
        }

        var body: some View {
            let isBusy = installations.isBusy(location)
            VStack(alignment: .leading, spacing: 6) {
                Text(location.configRoot ?? folderPath).textSelection(.enabled)
                HStack {
                    statusLabel
                    Spacer()
                    if isBusy {
                        ProgressView().controlSize(.small)
                        if let phase = state.phase, !phase.isEmpty {
                            Text(phase)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("Check") { installations.startRefresh(location) }
                    Button(installLabel) { installations.startUpdate(location) }
                        .disabled(state.bundledVersion == nil || state.status == .agentUnavailable)
                    if case .installed = state.status {
                        Button("Uninstall") { installations.startUninstall(location) }
                    }
                    if let onRemove {
                        Button("Remove Folder") {
                            installations.forget(location)
                            onRemove()
                        }
                    }
                }
                .controlSize(.small)
                .disabled(isBusy)
                if let version = state.bundledVersion {
                    Text("Bundled with this CtrlX: v\(version)\(state.updateAvailable ? " — update available" : "")")
                        .font(.caption).foregroundStyle(state.updateAvailable ? .orange : .secondary)
                }
                if let error = state.error {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                if let change = state.lastChange {
                    Group {
                        if location.pluginID == "codex", change == .installed {
                            Text("New Codex sessions launched by CtrlX skip trust checks for all enabled hooks. If an existing session reports “hook approval required”, run /hooks and trust the updated hooks to continue without restarting.")
                        } else {
                            Text("Restart your \(agentName) sessions to load the changed CtrlX plugin. Running sessions have not been restarted.")
                        }
                    }
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
            }
            .accessibilityIdentifier("agentPluginInstallation-\(location.pluginID)-\(location.configRoot ?? "default")")
            .task(id: location) { await installations.refresh(location) }
        }

        private var installLabel: String {
            if case .notInstalled = state.status {
                return "Install"
            }
            return "Update"
        }

        @ViewBuilder private var statusLabel: some View {
            switch state.status {
            case let .installed(version):
                if let hooks = AgentPluginResourceClient.hooksVersionIfSkillsMissing(version) {
                    Text(hooks == "unknown" ? "Partially installed — skills missing; hooks version unknown" : "Partially installed — skills missing; hooks v\(hooks)")
                } else {
                    Text(version.map { "Installed v\($0)" } ?? "Installed — version unknown")
                }
            case .notInstalled: Text("Not installed")
            case .agentUnavailable: Text("Agent CLI not found").foregroundStyle(.orange)
            case let .checkFailed(message): Text("Check failed: \(message)").foregroundStyle(.red)
            case nil: Text("Checking installation…")
            }
        }
    }
#endif

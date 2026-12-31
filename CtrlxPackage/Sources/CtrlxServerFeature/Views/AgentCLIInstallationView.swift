#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerRuntime
    import AppKit
    import CtrlxCommon
    import SwiftUI

    public struct AgentCLIInstallationView: View {
        @Environment(AppCoordinator.self) private var coordinator
        @Environment(\.dismiss) private var dismiss
        @Environment(\.openWindow) private var openWindow

        public init() { }

        public var body: some View {
            Group {
                if let installations = coordinator.agentCLIInstallations {
                    AgentCLIInstallationContent(installations: installations, close: { dismiss() }, launch: { agent in
                        coordinator.pendingAgentCLILaunch = agent.id
                        openWindow(id: "panes")
                        dismiss()
                    })
                } else {
                    ProgressView("Preparing Agent setup…")
                }
            }
            .frame(minWidth: 540, minHeight: 420)
        }
    }

    struct AgentCLIUpdateBanner: View {
        @Environment(AppCoordinator.self) private var coordinator
        @Environment(AppSettings.self) private var settings
        @Environment(\.openSettings) private var openSettings
        @Environment(\.openWindow) private var openWindow

        var body: some View {
            if let installations = coordinator.agentCLIInstallations {
                AgentCLIUpdateBannerContent(
                    installations: installations,
                    openAgentSettings: { agentID in
                        coordinator.agentSettingsSelection = agentID
                        settings.selectedSettingsTab = .agents
                        openSettings()
                    },
                    openSetupDetails: {
                        installations.dismissStartupPrompt()
                        openWindow(id: "agent-cli-setup")
                    }
                )
            }
        }
    }

    struct AgentCLIUpdateBannerContent: View {
        let installations: AgentCLIInstallations
        let openAgentSettings: (String) -> Void
        let openSetupDetails: () -> Void

        private var pendingUpdates: [AgentCLIUpdate] {
            installations.updates
        }

        private var activeUpdates: [AgentCLIActiveUpdate] {
            installations.activeUpdates
        }

        private var failedOutcomes: [(agent: InstallableAgentCLI, message: String)] {
            installations.bannerOutcomeItems.compactMap { item in
                guard case let .failed(_, message) = item.outcome else { return nil }
                return (item.agent, message)
            }
        }

        private var succeededOutcomes: [(agent: InstallableAgentCLI, installedVersion: String)] {
            installations.bannerOutcomeItems.compactMap { item in
                guard case let .succeeded(version) = item.outcome else { return nil }
                return (item.agent, version)
            }
        }

        private var hasVisibleRows: Bool {
            !pendingUpdates.isEmpty || !activeUpdates.isEmpty || !failedOutcomes.isEmpty || !succeededOutcomes.isEmpty
        }

        var body: some View {
            if hasVisibleRows {
                VStack(spacing: 0) {
                    if let update = pendingUpdates.first {
                        pendingUpdateRow(update, remainingCount: pendingUpdates.count - 1)
                    }
                    if !activeUpdates.isEmpty {
                        if !pendingUpdates.isEmpty {
                            Divider()
                        }
                        activeUpdatesRow
                    }
                    ForEach(Array(failedOutcomes.enumerated()), id: \.element.agent.id) { index, item in
                        if index > 0 || !pendingUpdates.isEmpty || !activeUpdates.isEmpty {
                            Divider()
                        }
                        failedOutcomeRow(agent: item.agent, message: item.message)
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
                .accessibilityIdentifier("agentCLIUpdateBanner")
            }
        }

        private func pendingUpdateRow(_ update: AgentCLIUpdate, remainingCount: Int) -> some View {
            let entry = installations.entries[update.agent] ?? .init()
            let canUpdate = entry.managedInstallation != nil
            let isChecking = installations.isBusy(update.agent)
            return HStack(spacing: 8) {
                Label(
                    "A newer \(update.agent.cliDisplayName) is available: v\(update.latestVersion) (installed v\(update.installedVersion)).",
                    symbol: .infoCircle
                )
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
                        installations.startBannerUpdate(update)
                    }
                    .disabled(isChecking)
                    .accessibilityIdentifier("agentCLIUpdateBannerUpdate")
                    Button("Settings…") {
                        openAgentSettings(update.agent.id)
                    }
                } else {
                    Button("Review in Settings…") {
                        openAgentSettings(update.agent.id)
                        installations.dismiss(update)
                    }
                }
                Button("Dismiss") {
                    installations.dismiss(update)
                }
                .accessibilityIdentifier("agentCLIUpdateBannerDismiss")
            }
            .padding(10)
        }

        private var activeUpdatesRow: some View {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                if activeUpdates.count == 1, let active = activeUpdates.first {
                    Text("Updating \(active.agent.cliDisplayName)…")
                    if let phase = active.phase, !phase.isEmpty {
                        Text(phase)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    let names = activeUpdates.map(\.agent.cliDisplayName).joined(separator: ", ")
                    Text("Updating \(activeUpdates.count) CLIs in background: \(names)…")
                }
                Spacer()
                Button("Details…") {
                    openSetupDetails()
                }
                Button("Cancel") {
                    installations.cancelUpdates()
                }
                .accessibilityIdentifier("agentCLIUpdateBannerCancel")
            }
            .padding(10)
            .accessibilityIdentifier("agentCLIUpdateBannerProgress")
        }

        private func failedOutcomeRow(agent: InstallableAgentCLI, message: String) -> some View {
            let canRetry = installations.entries[agent]?.managedInstallation != nil && !installations.isBusy(agent)
            return HStack(spacing: 8) {
                Label("\(agent.cliDisplayName) update failed: \(message)", symbol: .exclamationmarkTriangle)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                Spacer()
                if canRetry {
                    Button("Retry") {
                        installations.retryBannerUpdate(agent)
                    }
                    .accessibilityIdentifier("agentCLIUpdateBannerRetry-\(agent.id)")
                }
                Button("Review in Settings…") {
                    openAgentSettings(agent.id)
                    installations.dismissBannerOutcome(agent)
                }
                Button("Dismiss") {
                    installations.dismissBannerOutcome(agent)
                }
            }
            .padding(10)
            .accessibilityIdentifier("agentCLIUpdateBannerFailure-\(agent.id)")
        }

        private var succeededOutcomeRow: some View {
            HStack(spacing: 8) {
                if succeededOutcomes.count == 1, let item = succeededOutcomes.first {
                    let suffix = item.installedVersion.isEmpty ? "" : " to v\(item.installedVersion)"
                    Label("Updated \(item.agent.cliDisplayName)\(suffix).", symbol: .checkmarkCircle)
                        .foregroundStyle(.green)
                } else {
                    let names = succeededOutcomes.map(\.agent.cliDisplayName).joined(separator: ", ")
                    Label("Updated \(succeededOutcomes.count) CLIs: \(names).", symbol: .checkmarkCircle)
                        .foregroundStyle(.green)
                }
                Spacer()
                Button("Dismiss") {
                    installations.dismissSucceededBannerOutcomes()
                }
                .accessibilityIdentifier("agentCLIUpdateBannerDismissSuccess")
            }
            .padding(10)
            .accessibilityIdentifier("agentCLIUpdateBannerSuccess")
        }
    }

    struct AgentCLIUpdateRows: View {
        let agent: InstallableAgentCLI
        @Environment(AppCoordinator.self) private var coordinator

        var body: some View {
            if let installations = coordinator.agentCLIInstallations {
                let entry = installations.entries[agent] ?? .init()
                let isAgentBusy = installations.isBusy(agent)
                Group {
                    LabeledContent("Installed", value: installedVersion(entry))
                    LabeledContent("Latest", value: entry.latestVersion ?? "Not checked")

                    HStack(spacing: 8) {
                        Button("Check Now") { installations.refresh(agent) }
                            .disabled(isAgentBusy)
                            .accessibilityIdentifier("agentCLICheckUpdate-\(agent.id)")

                        if isAgentBusy {
                            ProgressView().controlSize(.small)
                            if let phase = entry.phase, !phase.isEmpty {
                                Text(phase)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        if entry.updateAvailable {
                            Button("Update") { installations.maintain(agent, action: .update) }
                                .disabled(isAgentBusy || entry.managedInstallation == nil)
                                .accessibilityIdentifier("agentCLIUpdate-\(agent.id)")
                        } else if entry.latestVersion != nil, entry.installedVersion != nil {
                            Label("Up to date", symbol: .checkmarkCircle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if let checked = entry.latestCheckedAt {
                            Text("Checked \(checked, format: .relative(presentation: .named))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if entry.updateAvailable, entry.managedInstallation == nil {
                        Text("Manage this update with the installation's original installer.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(entry.updateErrorMessages, id: \.self) { error in
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
            }
        }

        private func installedVersion(_ entry: AgentCLIInstallation) -> String {
            if let version = entry.installedVersion {
                return version
            }
            switch entry.availability {
            case .missing: return "Not installed"
            case .unavailable: return "Unavailable"
            default: return "Checking…"
            }
        }
    }

    struct AgentCLIInstallationContent: View {
        @Bindable var installations: AgentCLIInstallations
        let close: () -> Void
        let launch: (InstallableAgentCLI) -> Void
        @State private var selected = Set(InstallableAgentCLI.allCases)
        @State private var showsLog = false

        private var log: String {
            InstallableAgentCLI.allCases.compactMap { agent in
                guard let text = installations.entries[agent]?.log, !text.isEmpty else { return nil }
                return "\(agent.name)\n\(text)"
            }.joined(separator: "\n\n")
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                Text("Agent Setup").font(.title2.bold())
                Text("Install, update, or repair agents on this Mac. Sign in when you first open an agent.")
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(InstallableAgentCLI.allCases) { agent in
                            agentRow(agent)
                        }
                        Toggle("Remind me at startup when an agent is missing", isOn: $installations.remindAtStartup)
                            .accessibilityIdentifier("agentCLIReminder")
                        DisclosureGroup("Activity log", isExpanded: $showsLog) {
                            ScrollView {
                                Text(log.isEmpty ? "No output yet." : log)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(height: 140)
                            Button("Copy Log") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(log, forType: .string)
                            }
                            .disabled(log.isEmpty)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    if installations.isPerformingOperation {
                        Button("Cancel") { installations.cancel() }
                            .accessibilityIdentifier("agentCLICancel")
                    } else {
                        Button("Check Again") { installations.refresh() }.disabled(installations.isBusy)
                    }
                    Spacer()
                    Button(installations.isPerformingOperation ? "Continue in Background" : installations.missing.isEmpty ? "Done" : "Later") { close() }
                    if !installations.missing.isEmpty {
                        Button("Install Selected") {
                            installations.install(selected)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selected.filter { installations.missing.contains($0) && !installations.isBusy($0) }.isEmpty)
                        .accessibilityIdentifier("agentCLIInstallSelected")
                    }
                }
            }
            .padding(24)
            .onAppear { installations.dismissStartupPrompt() }
            .onChange(of: installations.isPerformingOperation, initial: true) {
                if installations.isPerformingOperation {
                    showsLog = true
                }
            }
            .accessibilityIdentifier("agentCLISetup")
        }

        private func agentRow(_ agent: InstallableAgentCLI) -> some View {
            let entry = installations.entries[agent] ?? .init()
            let isAgentBusy = installations.isBusy(agent)
            return VStack(alignment: .leading, spacing: 6) {
                HStack {
                    if entry.availability == .missing {
                        Toggle(agent.name, isOn: Binding(
                            get: { selected.contains(agent) },
                            set: {
                                if $0 {
                                    selected.insert(agent)
                                } else {
                                    selected.remove(agent)
                                }
                            }
                        ))
                        .disabled(isAgentBusy)
                    } else {
                        Text(agent.name).font(.headline)
                    }
                    Spacer()
                    if let phase = entry.phase {
                        ProgressView().controlSize(.small)
                        Text(phase).font(.caption)
                        if let start = entry.startedAt {
                            Text(start, style: .timer).monospacedDigit().font(.caption)
                        }
                    } else {
                        availability(entry.availability, agent: agent, isAgentBusy: isAgentBusy)
                    }
                }
                if let installation = entry.managedInstallation {
                    HStack {
                        Text(installation.source.label).font(.caption).foregroundStyle(.secondary)
                        if let latest = entry.latestVersion {
                            Text(entry.updateAvailable ? "Latest v\(latest) available" : "Latest v\(latest)")
                                .font(.caption)
                                .foregroundStyle(entry.updateAvailable ? .orange : .secondary)
                        }
                        Spacer()
                        Button("Update") {
                            installations.maintain(agent, action: .update)
                        }
                        .accessibilityIdentifier("agentCLIUpdate-\(agent.id)")
                        Button("Repair Launch") {
                            installations.maintain(agent, action: .repair)
                        }
                        .help("Verify official signatures and clear download quarantine for this installation.")
                        .accessibilityIdentifier("agentCLIRepair-\(agent.id)")
                    }
                    .disabled(isAgentBusy)
                } else if case .available = entry.availability {
                    Text("Manage updates with this installation’s original installer.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error = entry.error {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }

        @ViewBuilder
        private func availability(_ status: AgentCLIAvailability?, agent: InstallableAgentCLI, isAgentBusy: Bool) -> some View {
            switch status {
            case let .available(path, version, _):
                Label(version, symbol: .checkmarkCircle).foregroundStyle(.green).help(path)
                Button("Open") { launch(agent) }.disabled(isAgentBusy || installations.entries[agent]?.error != nil)
            case .missing:
                Text("Not installed").foregroundStyle(.secondary)
            case let .unavailable(message):
                Text(message).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            case nil:
                ProgressView().controlSize(.small)
            }
        }
    }

    struct AgentCLIStartupPrompt: View {
        @Environment(AppCoordinator.self) private var coordinator
        @Environment(\.appearsActive) private var isActive
        @Environment(\.openWindow) private var openWindow

        var body: some View {
            Color.clear.frame(width: 0, height: 0)
                .onChange(of: coordinator.agentCLIInstallations?.startupPromptPending, initial: true) { presentIfNeeded() }
                .onChange(of: isActive) { presentIfNeeded() }
                .onChange(of: coordinator.agentCLIInstallations?.isBusy) { presentIfNeeded() }
        }

        private func presentIfNeeded() {
            if coordinator.agentCLIInstallations?.consumeStartupPrompt(isActive: isActive) == true {
                openWindow(id: "agent-cli-setup")
            }
        }
    }
#endif

#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerRuntime
    import CtrlxCommon
    import SwiftUI

    /// Priority-ordered categories for non-blocking top workspace banners.
    enum WorkspaceNotificationKind: Int, CaseIterable, Identifiable, Equatable, Sendable {
        case workspaceRecovery = 0
        case quotaRecovery = 1
        case appUpdate = 2
        case agentCLIUpdate = 3
        case agentPluginUpdate = 4

        var id: Int {
            rawValue
        }
    }

    /// Pure selection logic so banner prioritization and overflow counts can be
    /// verified deterministically in unit tests.
    enum WorkspaceNotificationQueuePolicy {
        static func activeKinds(
            hasWorkspaceRecovery: Bool,
            hasQuotaRecovery: Bool,
            hasAppUpdate: Bool,
            hasAgentCLIUpdate: Bool,
            hasAgentPluginUpdate: Bool
        ) -> [WorkspaceNotificationKind] {
            var active: [WorkspaceNotificationKind] = []
            if hasWorkspaceRecovery {
                active.append(.workspaceRecovery)
            }
            if hasQuotaRecovery {
                active.append(.quotaRecovery)
            }
            if hasAppUpdate {
                active.append(.appUpdate)
            }
            if hasAgentCLIUpdate {
                active.append(.agentCLIUpdate)
            }
            if hasAgentPluginUpdate {
                active.append(.agentPluginUpdate)
            }
            return active
        }
    }

    /// Consolidates top workspace notices into a priority queue so at most one
    /// banner occupies vertical workspace height by default, while keeping all
    /// lower-priority recovery actions one click away via a compact overflow pill.
    @MainActor
    struct WorkspaceNotificationQueueView: View {
        @Environment(AppCoordinator.self) private var coordinator
        @Environment(AppSettings.self) private var settings
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var expanded = false

        private var activeKinds: [WorkspaceNotificationKind] {
            let hasWorkspaceRecovery: Bool = {
                guard let recovery = coordinator.workspaceRecovery, settings.workspaceRecoveryMode != .disabled else {
                    return false
                }
                return !recovery.isReady || recovery.phase == .needsRecovery || recovery.error != nil
            }()
            let hasQuotaRecovery = !coordinator.dashboardStore.quotaRecoveryNotices.isEmpty
            let hasAppUpdate: Bool = {
                let state = coordinator.ctrlXAppUpdateService.state
                guard
                    state.updateAvailable,
                    let version = state.latestVersion,
                    let build = state.latestBuild
                else { return false }
                return coordinator.ctrlXAppUpdateReminders.shouldShow(.ctrlXApp(version: version, build: build))
            }()
            let hasAgentCLIUpdate: Bool = {
                guard let installs = coordinator.agentCLIInstallations else { return false }
                return !installs.updates.isEmpty
                    || !installs.activeUpdates.isEmpty
                    || !installs.bannerOutcomeItems.isEmpty
            }()
            let hasAgentPluginUpdate: Bool = {
                guard let installs = coordinator.agentPluginInstallations else { return false }
                return !installs.updates.isEmpty
                    || !installs.activeUpdates.isEmpty
                    || !installs.bannerOutcomeItems.isEmpty
            }()
            return WorkspaceNotificationQueuePolicy.activeKinds(
                hasWorkspaceRecovery: hasWorkspaceRecovery,
                hasQuotaRecovery: hasQuotaRecovery,
                hasAppUpdate: hasAppUpdate,
                hasAgentCLIUpdate: hasAgentCLIUpdate,
                hasAgentPluginUpdate: hasAgentPluginUpdate
            )
        }

        var body: some View {
            let kinds = activeKinds
            if let primary = kinds.first {
                let overflowCount = max(0, kinds.count - 1)
                VStack(spacing: 0) {
                    bannerView(for: primary)
                    if overflowCount > 0 {
                        if expanded {
                            ForEach(Array(kinds.dropFirst())) { kind in
                                Divider()
                                bannerView(for: kind)
                            }
                        }
                        HStack(spacing: 6) {
                            Spacer()
                            Button {
                                CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                                    expanded.toggle()
                                }
                            } label: {
                                Label(
                                    expanded
                                        ? "Hide \(overflowCount) more \(overflowCount == 1 ? "notice" : "notices")"
                                        : "+\(overflowCount) more \(overflowCount == 1 ? "notice" : "notices")",
                                    symbol: expanded ? .chevronUp : .chevronDown
                                )
                                .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.ctrlxPressable(showsHoverHighlight: true))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("workspace-banner-overflow-toggle")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .ctrlxSurface(.chromeBar, cornerRadius: 0)
                    }
                }
                .onChange(of: kinds.count) { _, count in
                    if count <= 1 {
                        expanded = false
                    }
                }
            }
        }

        @ViewBuilder
        private func bannerView(for kind: WorkspaceNotificationKind) -> some View {
            switch kind {
            case .workspaceRecovery:
                WorkspaceRecoveryStatusView()
            case .quotaRecovery:
                DashboardQuotaRecoveryBanner(store: coordinator.dashboardStore)
            case .appUpdate:
                CtrlXAppUpdateBanner()
            case .agentCLIUpdate:
                AgentCLIUpdateBanner()
            case .agentPluginUpdate:
                AgentPluginUpdateBanner()
            }
        }
    }
#endif

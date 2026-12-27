#if os(iOS)
    import CtrlxCommon
    import SwiftUI

    struct IOSPendingAttentionView: View {
        let open: (IOSPendingAttention) -> Void
        var isClearingCompleted = false
        var clearCompletedError: String?
        var onMarkCompletedRead: (() -> Void)?
        var onDismissClearError: (() -> Void)?
        @Environment(IOSSettings.self) private var settings
        @Environment(RoomStore.self) private var roomStore
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            let items = IOSPendingAttention.items(
                hosts: settings.pairedHosts,
                paneStates: roomStore.paneStates,
                catalogs: roomStore.workspaceCatalogsByHost,
                completedWorkflows: roomStore.unreadCompletedWorkflowsByHost,
                completedWorkflowCounts: roomStore.unreadCompletedWorkflowCountByHost
            )
            let waitingItems = items.filter { $0.status != .completed }
            let completedItems = items.filter { $0.status == .completed }
            NavigationStack {
                Group {
                    if items.isEmpty {
                        ContentUnavailableView {
                            Label("Nothing needs attention", symbol: .bellFill)
                        }
                    } else {
                        List {
                            section("Waiting for You", items: waitingItems, isCompletedSection: false)
                            section("Completed", items: completedItems, isCompletedSection: true)
                        }
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let clearCompletedError {
                        HStack(alignment: .top, spacing: 8) {
                            Symbols.exclamationmarkTriangle.image
                                .foregroundStyle(.orange)
                            Text(clearCompletedError)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            if let onDismissClearError {
                                Button(action: onDismissClearError) {
                                    Symbols.xmark.image
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.ctrlxToolbarIcon)
                                .accessibilityLabel("Dismiss error")
                            }
                        }
                        .padding(.horizontal)
                        .padding(.vertical, 6)
                        .ctrlxSurface(.banner, cornerRadius: 0)
                        .overlay(alignment: .bottom) { Divider() }
                    }
                }
                .navigationTitle("Needs Attention")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
        }

        @ViewBuilder
        private func section(_ title: String, items: [IOSPendingAttention], isCompletedSection: Bool) -> some View {
            if !items.isEmpty {
                Section {
                    ForEach(items) { item in
                        Button {
                            open(item)
                        } label: {
                            HStack {
                                if item.status == .reply {
                                    Symbols.questionmarkCircle.image
                                        .foregroundStyle(.orange)
                                        .accessibilityLabel("Questions")
                                } else if item.status == .stalled {
                                    Symbols.exclamationmarkTriangle.image
                                        .foregroundStyle(.orange)
                                        .accessibilityLabel("Step may be stuck")
                                } else if item.workflow != nil || item.opensWorkflowHost, item.status == .completed {
                                    Symbols.flowchart.image
                                        .foregroundStyle(.green)
                                        .accessibilityLabel("Workflow completed")
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.tabName)
                                        .font(.headline)
                                    Text(item.sessionName.isEmpty ? item.hostName : "\(item.hostName) · \(item.sessionName)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    if !item.canOpen {
                                        Text("Tab location unavailable")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    } else if item.status != .completed {
                                        Text(item.status.rawValue)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if item.canOpen {
                                    Symbols.chevronRight.image
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                        .accessibilityHidden(true)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!item.canOpen)
                    }
                } header: {
                    HStack(spacing: 8) {
                        Text(title)
                        Spacer()
                        if isCompletedSection, let onMarkCompletedRead {
                            if isClearingCompleted {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Button("Mark All Read", action: onMarkCompletedRead)
                                .font(.subheadline.weight(.medium))
                                .textCase(nil)
                                .disabled(isClearingCompleted)
                                .accessibilityIdentifier("attention-mark-completed-read")
                        }
                    }
                }
            }
        }
    }
#endif

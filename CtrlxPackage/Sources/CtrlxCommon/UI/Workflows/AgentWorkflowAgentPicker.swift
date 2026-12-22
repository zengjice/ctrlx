import CtrlxNetworking
import SwiftUI

@MainActor
struct AgentWorkflowAgentPicker: View {
    enum Purpose {
        case role(UUID)
    }

    let instances: [AgentWorkflowInstance]
    let definition: AgentWorkflowDefinition
    let purpose: Purpose
    var occupancy: AgentWorkflowOccupancy = .unknown
    var checkingOccupancy = false
    let refreshing: Bool
    let error: String?
    let refresh: () async -> Void
    let choose: (AgentWorkflowInstance) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var available: [AgentWorkflowInstance] {
        let candidates: [AgentWorkflowInstance]
        switch purpose {
        case let .role(roleID):
            let currentIDs = Set(definition.agents.filter { $0.id != roleID }.compactMap { definition.instance(for: $0.id, in: instances)?.id })
            candidates = instances.filter { !currentIDs.contains($0.id) }
        }
        return candidates.enumerated().sorted { lhs, rhs in
            let leftRank = availabilityRank(for: lhs.element)
            let rightRank = availabilityRank(for: rhs.element)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func availabilityRank(for instance: AgentWorkflowInstance) -> Int {
        if occupancy.occupyingRun(for: instance) != nil {
            return 3
        }
        if instance.capabilityIssue != nil || instance.readiness == .unavailable {
            return 2
        }
        return instance.readiness == .ready ? 0 : 1
    }

    private var filtered: [AgentWorkflowInstance] {
        available.filter { instance in
            guard !search.isEmpty else { return true }
            let occupiedName = occupancy.occupyingRun(for: instance)?.name ?? ""
            let statusTerm = occupancy.occupyingRun(for: instance) != nil
                ? "In use"
                : (instance.readiness == .ready && !occupancy.isKnown ? "Status unverified" : instance.readiness.shortTitle)
            return [
                instance.displayName,
                instance.workingDirectory,
                instance.paneID,
                instance.pluginID,
                statusTerm,
                occupiedName,
            ].contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        switch purpose {
        case .role:
            ContentUnavailableView("No more Agents available", symbol: .sparkles, description: "Start an Agent tab on this Host, then refresh this list.")
        }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filtered) { instance in
                    let occupied = occupancy.occupyingRun(for: instance)
                    Button {
                        choose(instance)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("\(instance.displayName) · \(instance.paneID)")
                                    .font(.body)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text(instance.pluginID)
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(.quaternary, in: .capsule)
                                statusPill(for: instance, occupied: occupied)
                            }
                            Text(instance.workingDirectory)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            if let occupied {
                                Text("In use by “\(occupied.name)” (\(occupied.status.title))")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            } else if let issue = instance.capabilityIssue {
                                Text(issue)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("workflow-choose-agent-\(instance.id)")
                }
                if filtered.isEmpty {
                    if refreshing {
                        ProgressView("Loading Agents…")
                    } else if available.isEmpty {
                        emptyState.accessibilityIdentifier("workflow-agent-picker-empty")
                    } else {
                        ContentUnavailableView.search(text: search)
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
            .searchable(text: $search, prompt: "Find by name, engine, directory or status")
            .navigationTitle("Choose role's Agent")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("workflow-agent-picker-cancel")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await refresh() } } label: { Label("Refresh Agents", symbol: .arrowClockwise) }.disabled(refreshing)
                }
            }
            .task { await refresh() }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 580, minHeight: 360, idealHeight: 500)
        #endif
    }

    @ViewBuilder
    private func statusPill(for instance: AgentWorkflowInstance, occupied: AgentWorkflowRunSummary?) -> some View {
        if let occupied {
            Text("In use · \(occupied.status.title)")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(.orange)
                .background(Color.orange.opacity(0.14), in: .capsule)
        } else if instance.readiness != .ready {
            Text(instance.readiness.shortTitle)
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(instance.readiness.badgeColor)
                .background(instance.readiness.badgeColor.opacity(0.14), in: .capsule)
        } else if occupancy.isKnown {
            Text(instance.readiness.shortTitle)
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(instance.readiness.badgeColor)
                .background(instance.readiness.badgeColor.opacity(0.14), in: .capsule)
        } else {
            Text(checkingOccupancy ? "Checking…" : "Status unverified")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .foregroundStyle(.secondary)
                .background(.quaternary, in: .capsule)
        }
    }
}

import CtrlxNetworking
import Foundation
import Observation

/// Independent per-pane routing identity for an Agent tab inside a mixed-Host
/// Project workbench. Never keys multiple Hosts by tmux pane ID alone (#4).
public struct ProjectPaneRoute: Equatable, Hashable, Identifiable, Sendable {
    public let agentID: AgentID
    public let host: RoomHostKey
    public let pairID: String?
    public let hostID: UUID
    public let hostDisplayName: String
    public let sessionName: String?
    public let roomID: UUID?
    public let windowStableID: String?
    public let tmuxPaneID: String?
    public let title: String
    public let subtitle: String?
    public let pluginID: String?
    public let isOnline: Bool
    public let isWorking: Bool
    public let needsAttention: Bool
    public let hasPendingQuestions: Bool
    public let hasActiveWorkflow: Bool

    public var id: AgentID {
        agentID
    }

    /// Unique SwiftUI view identity combining Host identity and durable pane UUID so
    /// two panes with the same tmux pane ID (e.g. `%1` on Host A and `%1` on Host B)
    /// never collide in mixed-Host split views.
    public var viewIdentity: String {
        "\(host.storageKey):\(hostID.uuidString):\(agentID.paneID.uuidString)"
    }

    public init(
        agentID: AgentID,
        host: RoomHostKey,
        pairID: String? = nil,
        hostID: UUID,
        hostDisplayName: String,
        sessionName: String? = nil,
        roomID: UUID? = nil,
        windowStableID: String? = nil,
        tmuxPaneID: String? = nil,
        title: String,
        subtitle: String? = nil,
        pluginID: String? = nil,
        isOnline: Bool,
        isWorking: Bool = false,
        needsAttention: Bool = false,
        hasPendingQuestions: Bool = false,
        hasActiveWorkflow: Bool = false
    ) {
        self.agentID = agentID
        self.host = host
        self.pairID = pairID
        self.hostID = hostID
        self.hostDisplayName = hostDisplayName
        self.sessionName = sessionName
        self.roomID = roomID
        self.windowStableID = windowStableID
        self.tmuxPaneID = tmuxPaneID
        self.title = title
        self.subtitle = subtitle
        self.pluginID = pluginID
        self.isOnline = isOnline
        self.isWorking = isWorking
        self.needsAttention = needsAttention
        self.hasPendingQuestions = hasPendingQuestions
        self.hasActiveWorkflow = hasActiveWorkflow
    }
}

/// Live cross-Host aggregate status displayed on Project rows and headers.
public struct ProjectLiveSummary: Equatable, Sendable {
    public let totalMembers: Int
    public let onlineCount: Int
    public let workingCount: Int
    public let attentionCount: Int
    public let hostCount: Int
    public let hasOfflineMembers: Bool

    public init(routes: [ProjectPaneRoute]) {
        self.totalMembers = routes.count
        self.onlineCount = routes.filter(\.isOnline).count
        self.workingCount = routes.filter { $0.isOnline && $0.isWorking }.count
        self.attentionCount = routes.filter { $0.isOnline && ($0.needsAttention || $0.hasPendingQuestions) }.count
        self.hostCount = Set(routes.map(\.hostID)).count
        self.hasOfflineMembers = onlineCount < totalMembers
    }
}

/// Per-Project workbench selection and mixed-Host split state.
/// Each split side resolves its own independent `ProjectPaneRoute` so Local + Remote
/// or Remote A + Remote B panes operate side-by-side without sharing Room state.
@MainActor
@Observable
public final class ProjectWorkbenchState {
    public enum SplitSide: Equatable, Hashable, Sendable {
        case left
        case right
    }

    public var selectedLeftAgentID: AgentID?
    public var selectedRightAgentID: AgentID?
    public var isSplit = false
    public var splitRatio: CGFloat = 0.5
    public var focusedSide: SplitSide = .left

    public init() { }

    public func reconcile(routes: [ProjectPaneRoute]) {
        let validIDs = Set(routes.map(\.agentID))

        if let left = selectedLeftAgentID, !validIDs.contains(left) {
            selectedLeftAgentID = nil
        }
        if let right = selectedRightAgentID, !validIDs.contains(right) {
            selectedRightAgentID = nil
        }

        if selectedLeftAgentID == nil {
            selectedLeftAgentID = routes.first(where: { $0.isOnline && $0.agentID != selectedRightAgentID })?.agentID
                ?? routes.first(where: { $0.agentID != selectedRightAgentID })?.agentID
                ?? selectedRightAgentID
        }

        if selectedRightAgentID == selectedLeftAgentID {
            selectedRightAgentID = nil
        }

        if isSplit {
            if selectedRightAgentID == nil {
                selectedRightAgentID = routes.first(where: { $0.isOnline && $0.agentID != selectedLeftAgentID })?.agentID
                    ?? routes.first(where: { $0.agentID != selectedLeftAgentID })?.agentID
            }
            if selectedRightAgentID == nil {
                isSplit = false
                focusedSide = .left
            }
        } else {
            selectedRightAgentID = nil
            focusedSide = .left
        }
    }

    public func select(_ agentID: AgentID, on explicitSide: SplitSide? = nil) {
        if let explicitSide {
            switch explicitSide {
            case .left:
                if isSplit, selectedRightAgentID == agentID {
                    selectedRightAgentID = selectedLeftAgentID
                }
                selectedLeftAgentID = agentID
                focusedSide = .left
            case .right:
                if selectedLeftAgentID == agentID {
                    focusedSide = .left
                    return
                }
                isSplit = true
                selectedRightAgentID = agentID
                focusedSide = .right
            }
            return
        }

        if isSplit {
            if selectedRightAgentID == agentID {
                focusedSide = .right
                return
            }
            if selectedLeftAgentID == agentID {
                focusedSide = .left
                return
            }
            switch focusedSide {
            case .left:
                selectedLeftAgentID = agentID
            case .right:
                selectedRightAgentID = agentID
            }
        } else {
            selectedLeftAgentID = agentID
            focusedSide = .left
        }
    }

    public func toggleSplit(for agentID: AgentID, in routes: [ProjectPaneRoute]) {
        if isSplit {
            if selectedRightAgentID == agentID {
                closeSplit()
                return
            }
            if selectedLeftAgentID == agentID {
                if let right = selectedRightAgentID {
                    selectedLeftAgentID = right
                    selectedRightAgentID = agentID
                    focusedSide = .right
                } else {
                    closeSplit()
                }
                return
            }
            selectedRightAgentID = agentID
            focusedSide = .right
            return
        }

        guard routes.count >= 2 else { return }
        if selectedLeftAgentID == nil {
            selectedLeftAgentID = routes.first(where: { $0.agentID != agentID })?.agentID
        }
        if selectedLeftAgentID == agentID {
            let other = routes.first(where: { $0.isOnline && $0.agentID != agentID })?.agentID
                ?? routes.first(where: { $0.agentID != agentID })?.agentID
            guard let other else { return }
            selectedRightAgentID = other
            isSplit = true
            focusedSide = .right
        } else {
            selectedRightAgentID = agentID
            isSplit = true
            focusedSide = .right
        }
    }

    public func closeSplit() {
        isSplit = false
        selectedRightAgentID = nil
        focusedSide = .left
    }

    public func resolvedLeft(in routes: [ProjectPaneRoute]) -> ProjectPaneRoute? {
        if let selectedLeftAgentID, let exact = routes.first(where: { $0.agentID == selectedLeftAgentID }) {
            return exact
        }
        return routes.first(where: \.isOnline) ?? routes.first
    }

    public func resolvedRight(in routes: [ProjectPaneRoute]) -> ProjectPaneRoute? {
        guard isSplit, let selectedRightAgentID else { return nil }
        return routes.first(where: { $0.agentID == selectedRightAgentID })
    }

    public func activeRoute(in routes: [ProjectPaneRoute]) -> ProjectPaneRoute? {
        if isSplit, focusedSide == .right, let right = resolvedRight(in: routes) {
            return right
        }
        return resolvedLeft(in: routes)
    }
}

public extension WorkspaceProjectStore {
    var offlineReadOnlyBannerText: String? {
        guard isReadOnlyCache else { return nil }
        switch source {
        case .relayAccount:
            return "Offline cache (read-only). Connected Agents still work; reconnect to edit Projects or start cross-Host workflows."
        case let .primaryRemoteHost(_, _, hostName):
            return "Primary Host “\(hostName)” is offline (read-only cache). Reconnect or choose another Primary Host to edit Projects."
        case .localHost,
             .unconfigured:
            return nil
        }
    }
}

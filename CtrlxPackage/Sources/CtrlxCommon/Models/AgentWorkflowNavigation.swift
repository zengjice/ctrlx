import CtrlxNetworking
import Observation
import SwiftUI

/// Client-owned navigation. Execution and membership still come from the Host.
@MainActor
@Observable
final public class AgentWorkflowNavigation {
    public enum Destination: Hashable {
        case host(String)
        case configuration(route: String, hostID: UUID, id: UUID)
        case run(route: String, hostID: UUID, id: UUID)
        case agent(route: String, pane: WorkspacePaneIdentity)

        public var route: String {
            switch self {
            case let .host(route),
                 let .configuration(route, _, _),
                 let .run(route, _, _),
                 let .agent(route, _): route
            }
        }
    }

    public var path: [Destination] = []
    public var isPresented = false

    public init() { }

    public func openHost(route: String) {
        path = [.host(route)]
        isPresented = true
    }

    public func open(path: [Destination]) {
        self.path = path
        isPresented = true
    }

    /// Resolves a direct host route when the choice is unambiguous (one paired
    /// host, or one connected host among several). Returns `nil` when the user
    /// should pick from the Hosts list first.
    public static func preferredHostRoute(hosts: [(route: String, isConnected: Bool)]) -> String? {
        if hosts.count == 1 {
            return hosts[0].route
        }
        let connected = hosts.filter(\.isConnected)
        if connected.count == 1 {
            return connected[0].route
        }
        return nil
    }

    public func openPreferredHost(hosts: [(route: String, isConnected: Bool)]) {
        if let route = Self.preferredHostRoute(hosts: hosts) {
            openHost(route: route)
        } else {
            path = []
            isPresented = true
        }
    }

    public func open(_ target: AgentWorkflowNotificationTarget, route: String) {
        path = [.host(route), .run(route: route, hostID: target.hostID, id: target.runID)]
        isPresented = true
    }

    public func open(for pane: WorkspacePaneIdentity, route: String) {
        path = [.host(route), .agent(route: route, pane: pane)]
        isPresented = true
    }

    func startRun(
        _ attempt: ManageAgentWorkflows.Operation, endpoint: AgentWorkflowEndpoint,
        hostID: UUID, configurationID: UUID, sourceRunID: UUID? = nil,
        fromSplitSidebar: Bool = false
    ) async throws -> AgentWorkflowRunState {
        let originalPath = path
        let configuration = Destination.configuration(route: endpoint.id, hostID: hostID, id: configurationID)
        let sourceRun = sourceRunID.map { Destination.run(route: endpoint.id, hostID: hostID, id: $0) }
        let fromAgentList: Bool
        if case let .some(.agent(route, _)) = originalPath.last {
            fromAgentList = route == endpoint.id
        } else {
            fromAgentList = false
        }
        let response = try await endpoint.request(attempt, hostID: hostID)
        guard let run = response.run else {
            if let rejection = response.startRejection {
                throw rejection
            }
            throw AgentWorkflowError("The Host did not confirm the workflow. Retry to check this request.")
        }
        // The Host start can succeed after the operator leaves its configuration.
        if !Task.isCancelled, path == originalPath {
            let destination = Destination.run(route: endpoint.id, hostID: hostID, id: run.summary.id)
            if fromSplitSidebar {
                path = [.host(endpoint.id), destination]
            } else if let sourceRun, originalPath.last == sourceRun {
                path[path.count - 1] = destination
            } else if originalPath.last == configuration || originalPath.last == .host(endpoint.id) || fromAgentList {
                path.append(destination)
            }
        }
        return run
    }
}

private struct OpenWorkflowsWindowKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

public extension EnvironmentValues {
    @Entry var agentWorkflowNavigation: AgentWorkflowNavigation? = nil

    var openWorkflowsWindow: (@MainActor () -> Void)? {
        get { self[OpenWorkflowsWindowKey.self] }
        set { self[OpenWorkflowsWindowKey.self] = newValue }
    }
}

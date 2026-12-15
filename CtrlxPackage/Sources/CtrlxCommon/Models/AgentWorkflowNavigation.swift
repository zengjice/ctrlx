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
        hostID: UUID, configurationID: UUID
    ) async throws -> AgentWorkflowRunState {
        let originalPath = path
        let configuration = Destination.configuration(route: endpoint.id, hostID: hostID, id: configurationID)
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
        if !Task.isCancelled, path == originalPath, originalPath.last == configuration || originalPath.last == .host(endpoint.id) || fromAgentList {
            path.append(.run(route: endpoint.id, hostID: hostID, id: run.summary.id))
        }
        return run
    }
}

public extension EnvironmentValues {
    @Entry var agentWorkflowNavigation: AgentWorkflowNavigation? = nil
}

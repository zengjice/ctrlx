import CtrlxNetworking
import Foundation

package struct AgentWorkflowDiagramLayout {
    package enum ConnectionKind { case output, completionOnly, approval, repeatLoop }
    package struct Connection {
        package let source: UUID
        package let target: UUID
        package let kind: ConnectionKind
    }

    package let frames: [UUID: CGRect]
    package let size: CGSize
    package let connections: [Connection]

    package init(definition: AgentWorkflowDefinition, nodeSize: CGSize = CGSize(width: 164, height: 92)) {
        let ids = Set(definition.nodes.map(\.id))
        let edges = definition.edges.filter { ids.contains($0.source) && ids.contains($0.target) }
        var ranks: [UUID: Int] = [:]
        var remaining = ids
        while !remaining.isEmpty {
            let ready = definition.nodes.filter { node in
                remaining.contains(node.id) && !edges.contains { $0.target == node.id && remaining.contains($0.source) }
            }
            if ready.isEmpty {
                // Keep an unfinished/cyclic draft visible; saving still validates the graph.
                let base = (ranks.values.max() ?? -1) + 1
                for (offset, node) in definition.nodes.filter({ remaining.contains($0.id) }).enumerated() {
                    ranks[node.id] = base + offset
                }
                break
            }
            for node in ready {
                ranks[node.id] = edges.filter { $0.target == node.id }.compactMap { ranks[$0.source] }.map { $0 + 1 }.max() ?? 0
                remaining.remove(node.id)
            }
        }
        let afterLoop = definition.afterLoopNodeIDs
        if !afterLoop.isEmpty {
            let lastBody = ranks.filter { !afterLoop.contains($0.key) }.values.max() ?? 0
            let firstExit = ranks.filter { afterLoop.contains($0.key) }.values.min() ?? 0
            let shift = max(0, lastBody + 1 - firstExit)
            for id in afterLoop {
                ranks[id] = (ranks[id] ?? 0) + shift
            }
        }
        let columns = Dictionary(grouping: definition.nodes, by: { ranks[$0.id] ?? 0 })
        let rows = max(1, columns.values.map(\.count).max() ?? 1)
        let rowGap: CGFloat = 18
        let columnGap: CGFloat = 36
        let top: CGFloat = definition.loopExit == nil ? 14 : 44
        let bottom: CGFloat = definition.loop == nil ? 14 : 44
        let bodyHeight = CGFloat(rows) * nodeSize.height + CGFloat(rows - 1) * rowGap
        var frames: [UUID: CGRect] = [:]
        for (column, nodes) in columns {
            let height = CGFloat(nodes.count) * nodeSize.height + CGFloat(nodes.count - 1) * rowGap
            for (row, node) in nodes.enumerated() {
                frames[node.id] = CGRect(
                    x: 14 + CGFloat(column) * (nodeSize.width + columnGap),
                    y: top + (bodyHeight - height) / 2 + CGFloat(row) * (nodeSize.height + rowGap),
                    width: nodeSize.width, height: nodeSize.height
                )
            }
        }
        self.frames = frames
        self.size = CGSize(width: max(0, frames.values.map(\.maxX).max() ?? 0) + 14, height: top + bodyHeight + bottom)
        var connections = edges.map {
            Connection(source: $0.source, target: $0.target, kind: $0 == definition.loopExit ? .approval : $0.includesResult ? .output : .completionOnly)
        }
        if let loop = definition.loop, ids.contains(loop.finalNodeID), ids.contains(loop.entryNodeID ?? definition.entryNodeID) {
            connections.append(.init(source: loop.finalNodeID, target: loop.entryNodeID ?? definition.entryNodeID, kind: .repeatLoop))
        }
        self.connections = connections
    }
}

import CtrlxNetworking
import SwiftUI

struct AgentWorkflowDiagram: View {
    let definition: AgentWorkflowDefinition
    var state: AgentWorkflowRunState?
    var selectedStepID: UUID?
    var onSelectStep: ((UUID) -> Void)?
    @ScaledMetric(relativeTo: .subheadline) private var cardWidth = 164.0
    @ScaledMetric(relativeTo: .subheadline) private var cardHeight = 92.0

    var body: some View {
        let layout = AgentWorkflowDiagramLayout(definition: definition, nodeSize: CGSize(width: cardWidth, height: cardHeight))
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal) {
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        for edge in layout.connections {
                            draw(edge, in: layout, context: &context)
                        }
                    }.accessibilityHidden(true)
                    ForEach(Array(definition.nodes.enumerated()), id: \.element.id) { index, node in
                        if let frame = layout.frames[node.id] {
                            card(node, index: index)
                                .frame(width: frame.width, height: frame.height)
                                .position(x: frame.midX, y: frame.midY)
                        }
                    }
                }
                .frame(width: layout.size.width, height: layout.size.height)
            }
            .frame(height: layout.size.height)
            .accessibilityIdentifier("workflow-diagram")
            HStack(spacing: 14) {
                if layout.connections.contains(where: { $0.kind == .output }) {
                    legend("Output", color: .secondary)
                }
                if layout.connections.contains(where: { $0.kind == .completionOnly }) {
                    legend("Wait only", color: .secondary, dashed: true)
                }
                if definition.loop != nil {
                    legend("Repeat", color: .purple)
                }
                if definition.loopExit != nil {
                    legend("Approved", color: .teal)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func legend(_ title: String, color: Color, dashed: Bool = false) -> some View {
        HStack(spacing: 4) {
            Rectangle().fill(color).frame(width: 14, height: 2)
                .overlay {
                    if dashed {
                        Rectangle().fill(.background).frame(width: 3, height: 3)
                    }
                }
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }

    private func roleColor(for node: AgentWorkflowNode) -> Color {
        switch node.kind {
        case .approval: return .orange
        case .content: return .teal
        case .agent:
            let palette: [Color] = [.blue, .purple, .indigo, .pink, .mint, .cyan]
            if let roleID = node.agentInstanceID, let roleIndex = definition.agents.firstIndex(where: { $0.id == roleID }) {
                return palette[roleIndex % palette.count]
            }
            return .blue
        }
    }

    private func cardSubtitle(for node: AgentWorkflowNode) -> String {
        guard node.kind == .agent else { return node.kind.stepTitle }
        return definition.agents.first { $0.id == node.agentInstanceID }?.name ?? node.kind.stepTitle
    }

    private func card(_ node: AgentWorkflowNode, index: Int) -> some View {
        let color = roleColor(for: node)
        let current = state?.nodes.first { $0.id == node.id }
        let awaitingReply = current?.invocation?.awaitingStepCompletion == true
        let stalled = current?.invocation?.status == .running && current?.invocation?.stalledSince != nil && !awaitingReply
        let isSelected = selectedStepID == node.id
        let statusColor: Color = if awaitingReply || stalled {
            .orange
        } else {
            switch current?.invocation?.status {
            case .succeeded: .green
            case .failed: .red
            case .uncertain: .orange
            default: color
            }
        }
        let borderColor: Color = isSelected ? .accentColor : statusColor.opacity(0.38)
        let borderWidth: CGFloat = isSelected ? 2.5 : (current?.invocation?.status == .running || awaitingReply || stalled ? 2 : 1)
        let content = HStack(alignment: .top, spacing: 8) {
            Text("\(index + 1)")
                .font(.caption.weight(.semibold)).monospacedDigit()
                .frame(width: 23, height: 23)
                .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 5) {
                Text(node.name.isEmpty ? "Untitled step" : node.name)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(2)
                if let state, let current {
                    Text(Self.statusTitle(current, in: state))
                        .font(.caption2).foregroundStyle(statusColor).lineLimit(2)
                } else {
                    Label(
                        cardSubtitle(for: node),
                        symbol: definition.launchSpec(for: node.agentInstanceID) != nil ? .sparkles : node.kind.stepSymbol
                    )
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(color.opacity(isSelected ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 13))
        .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(borderColor, lineWidth: borderWidth) }
        .opacity(current?.isSkipped == true ? 0.55 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 13))
        return Group {
            if let onSelectStep {
                Button { onSelectStep(node.id) } label: { content }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("workflow-diagram-step-\(node.id)")
            } else {
                content
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("workflow-diagram-step-\(node.id)")
            }
        }
    }

    static func statusTitle(_ node: AgentWorkflowRunState.Node, in state: AgentWorkflowRunState) -> String {
        if node.invocation?.status == .succeeded, node.invocation?.acceptanceDecision?.outcome == .returnToLoop {
            return "Returned to loop"
        }
        if node.waitsForLoopExit == true {
            return "Waiting for loop approval"
        }
        if node.isSkipped {
            return state.hasExitedLoop == true ? "Skipped" : "First round only"
        }
        if let invocation = node.invocation {
            if invocation.awaitingStepCompletion {
                return "Waiting for Agent completion"
            }
            if invocation.status == .running, invocation.stalledSince != nil {
                return "May be stuck"
            }
            if [.running, .finishing].contains(state.summary.status), invocation.status == .running, invocation.waitingForBackgroundWork == true {
                return "Waiting on background"
            }
            return invocation.status.title
        }
        if state.summary.status.isTerminal {
            return "Not run"
        }
        if let autoCreate = node.autoCreateSummary {
            return autoCreate.hasPrefix("Launching") ? autoCreate : "Auto-create · Waiting"
        }
        return "Waiting"
    }

    private func draw(_ edge: AgentWorkflowDiagramLayout.Connection, in layout: AgentWorkflowDiagramLayout, context: inout GraphicsContext) {
        guard let source = layout.frames[edge.source], let target = layout.frames[edge.target] else { return }
        var path = Path()
        let end: CGPoint
        let direction: CGPoint
        let color: Color
        switch edge.kind {
        case .approval,
             .repeatLoop:
            let approval = edge.kind == .approval
            let same = edge.source == edge.target
            let start = CGPoint(x: source.midX + (same ? 20 : 0), y: approval ? source.minY : source.maxY)
            end = CGPoint(x: target.midX - (same ? 20 : 0), y: approval ? target.minY : target.maxY)
            let lane = approval ? 10.0 : layout.size.height - 10
            path.move(to: start)
            path.addCurve(to: end, control1: CGPoint(x: start.x, y: lane), control2: CGPoint(x: end.x, y: lane))
            color = approval ? .teal : .purple
            direction = CGPoint(x: 0, y: approval ? 1 : -1)
            context.draw(Text(approval ? "On approval" : "Next round").font(.caption2).foregroundColor(color), at: CGPoint(x: (start.x + end.x) / 2, y: approval ? 7 : layout.size.height - 7))
        case .output,
             .completionOnly:
            let start = CGPoint(x: source.maxX, y: source.midY)
            end = CGPoint(x: target.minX, y: target.midY)
            let middle = (start.x + end.x) / 2
            path.move(to: start)
            path.addCurve(to: end, control1: CGPoint(x: middle, y: start.y), control2: CGPoint(x: middle, y: end.y))
            color = .secondary.opacity(0.55)
            direction = CGPoint(x: 1, y: 0)
        }
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: edge.kind == .completionOnly ? [4, 4] : []))
        var arrow = Path()
        arrow.move(to: end)
        arrow.addLine(to: CGPoint(x: end.x - direction.x * 6 - direction.y * 3, y: end.y - direction.y * 6 + direction.x * 3))
        arrow.addLine(to: CGPoint(x: end.x - direction.x * 6 + direction.y * 3, y: end.y - direction.y * 6 - direction.x * 3))
        arrow.closeSubpath()
        context.fill(arrow, with: .color(color))
    }
}

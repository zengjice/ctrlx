import CtrlxNetworking
import Foundation
import SwiftUI

public extension AgentAttention {
    var symbol: Symbols {
        self == .question ? .questionmarkCircle : .bellBadgeFill
    }
}

public struct RoomStatusPresentation: Equatable, Sendable {
    enum Indicator: Equatable, Sendable {
        case attention(AgentAttention)
        case working
        case idle
    }

    let indicator: Indicator
    public let label: String

    public init?(agent: AgentSession?, cliState: CLIRoomState?, panes: some Sequence<PaneState>) {
        if let cliState {
            self = .init(cliState: cliState)
            return
        }
        guard let agent else { return nil }
        if AgentAttention(panes: panes) == .question {
            self.indicator = .attention(.question)
            self.label = AgentAttention.question.accessibilityLabel
            return
        }
        if let attention = AgentAttention(session: agent) {
            self.indicator = .attention(attention)
        } else {
            self.indicator = agent.isWorking ? .working : .idle
        }
        self.label = agent.statusLabel
    }

    public init(cliState: CLIRoomState) {
        switch cliState {
        case .working: self.indicator = .working
        case .idle: self.indicator = .idle
        case .waiting: self.indicator = .attention(.other)
        }
        self.label = cliState.statusLabel
    }
}

public struct RoomStatusIndicator: View {
    private let status: RoomStatusPresentation

    public init(status: RoomStatusPresentation) {
        self.status = status
    }

    public var body: some View {
        Group {
            switch status.indicator {
            case let .attention(attention):
                attention.symbol.image
                    .foregroundStyle(.orange)
            case .working:
                WorkingSpinner()
            case .idle:
                Symbols.sparkles.image
                    .foregroundStyle(.secondary)
            }
        }
        .contentTransition(.symbolEffect(.replace))
        .accessibilityLabel(status.label)
    }
}

private struct WorkingSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var diameter: CGFloat = 12

    private static let refreshInterval: TimeInterval = 1.0 / 12.0
    private static let cycleDuration: TimeInterval = 1.0

    var body: some View {
        let size = min(max(diameter, 12), 20)
        Group {
            if reduceMotion {
                Circle()
                    .trim(from: 0.12, to: 0.82)
                    .stroke(.secondary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            } else {
                TimelineView(.periodic(from: .now, by: Self.refreshInterval)) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: Self.cycleDuration)
                        / Self.cycleDuration
                    Circle()
                        .trim(from: 0.12, to: 0.82)
                        .stroke(.secondary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .rotationEffect(.degrees(phase * 360))
                }
            }
        }
        .frame(width: size, height: size)
    }
}

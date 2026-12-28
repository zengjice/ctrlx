import CtrlxCommon
import SwiftUI

/// Non-blocking top-center HUD giving immediate visual feedback when Quick Fork
/// (`Fork in Place`) starts, completes, or finishes in the background. Never
/// intercepts clicks, steals terminal focus, or changes terminal layout size.
@MainActor
struct QuickForkProgressOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var progress: QuickForkProgressState?
    var dismissDelay: Duration = QuickForkProgressState.completionDismissDelay

    var body: some View {
        Group {
            if let state = progress {
                pill(for: state)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .top)
                                .combined(with: .scale(scale: 0.96, anchor: .top))
                                .combined(with: .opacity)
                    )
            }
        }
        .padding(.top, 44)
        .padding(.horizontal, 16)
        .allowsHitTesting(false)
        .ctrlxAnimation(.snappy, value: progress)
        .task(id: progress) {
            guard let active = progress, !active.isForking else { return }
            try? await Task.sleep(for: dismissDelay)
            guard !Task.isCancelled else { return }
            progress = QuickForkProgressState.dismissIfMatching(current: progress, requestID: active.id)
        }
    }

    private func pill(for state: QuickForkProgressState) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                leadingIndicator(for: state)
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.title)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(state.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if state.isForking {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            if state.isForking {
                TerminalProgressBar(state: .indeterminate)
            } else {
                Color.green.opacity(0.65)
                    .frame(height: 3)
            }
        }
        .frame(minWidth: 200, maxWidth: 340, alignment: .leading)
        .ctrlxSurface(.floatingPanel, cornerRadius: CtrlxCornerRadius.lg)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(state.title), \(state.subtitle)")
        .accessibilityIdentifier("quick-fork-progress-hud")
    }

    @ViewBuilder
    private func leadingIndicator(for state: QuickForkProgressState) -> some View {
        if state.isForking {
            Symbols.arrowTriangleBranch.image
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.accentColor)
        } else {
            Symbols.checkmarkCircleFill.image
                .font(.body.weight(.semibold))
                .foregroundStyle(.green)
        }
    }
}

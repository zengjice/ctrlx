import CtrlxNetworking
import SwiftUI

/// Non-blocking status notice presented when a tab rename succeeds but secondary
/// Agent session title synchronization needs attention or manual retry.
public struct AgentSessionRenameNotice: Equatable, Identifiable, Sendable {
    public let id = UUID()
    public let message: String
    public let outcome: AgentSessionRenameFeedback.Outcome
    public let retryRequest: SyncAgentSessionTitle?
    public let hostID: String?
    public let windowBinding: ViewerWorkspaceInputBinding?

    public init(
        message: String,
        outcome: AgentSessionRenameFeedback.Outcome,
        retryRequest: SyncAgentSessionTitle? = nil,
        hostID: String? = nil,
        windowBinding: ViewerWorkspaceInputBinding? = nil
    ) {
        self.message = message
        self.outcome = outcome
        self.retryRequest = retryRequest
        self.hostID = hostID
        self.windowBinding = windowBinding
    }

    public static func make(
        feedback: AgentSessionRenameFeedback?,
        legacyWarning: String? = nil,
        windowID: String,
        expectedTitle: String,
        target: AgentSessionControlTarget?,
        hostID: String? = nil,
        windowBinding: ViewerWorkspaceInputBinding? = nil
    ) -> Self? {
        if let feedback {
            switch feedback.outcome {
            case .applied,
                 .sent:
                return nil
            case .unsupported,
                 .notSent,
                 .deferred,
                 .rejected,
                 .uncertain:
                guard let message = feedback.message, !message.isEmpty else { return nil }
                let retry: SyncAgentSessionTitle? = if feedback.canRetry, let target {
                    SyncAgentSessionTitle(windowId: windowID, expectedTitle: expectedTitle, target: target)
                } else {
                    nil
                }
                return Self(
                    message: message,
                    outcome: feedback.outcome,
                    retryRequest: retry,
                    hostID: hostID,
                    windowBinding: windowBinding
                )
            }
        }
        if let legacyWarning, !legacyWarning.isEmpty {
            return Self(message: legacyWarning, outcome: .deferred, retryRequest: nil, hostID: hostID, windowBinding: windowBinding)
        }
        return nil
    }
}

@MainActor
public struct AgentSessionRenameBannerView: View {
    let notice: AgentSessionRenameNotice
    let retrying: Bool
    let onRetry: (() -> Void)?
    let onDismiss: () -> Void

    public init(
        notice: AgentSessionRenameNotice,
        retrying: Bool,
        onRetry: (() -> Void)?,
        onDismiss: @escaping () -> Void
    ) {
        self.notice = notice
        self.retrying = retrying
        self.onRetry = onRetry
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(spacing: 10) {
            (notice.outcome == .uncertain ? Symbols.exclamationmarkTriangle.image : Symbols.infoCircle.image)
                .foregroundStyle(notice.outcome == .uncertain ? .orange : .secondary)
            Text(notice.message)
                .font(.footnote)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            if notice.retryRequest != nil, let onRetry {
                Button(action: onRetry) {
                    if retrying {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Retry Sync", symbol: .arrowClockwise)
                            .font(.footnote.weight(.medium))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(retrying)
                .accessibilityIdentifier("agent-rename-retry-sync")
            }
            Button(action: onDismiss) {
                Label("Dismiss", symbol: .xmark).labelStyle(.iconOnly)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agent-rename-dismiss-notice")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .task(id: notice.id) {
            // Auto-dismiss non-retryable notices; keep retryable notices visible until user acts or dismisses.
            guard notice.retryRequest == nil else { return }
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            onDismiss()
        }
    }
}

import CtrlxNetworking
import SwiftUI

#if os(macOS)
    import AppKit
#elseif os(iOS)
    import UIKit
#endif

/// Lightweight top-of-pane banner shown for cross-Agent handoff panes while
/// delivery is in progress, paused behind a startup/trust prompt (`awaitingDelivery`),
/// or in an unconfirmed (`uncertain`) / failed state. Disappears once accepted.
@MainActor
public struct AgentHandoffDeliveryBanner: View {
    let status: AgentHandoffPaneStatus
    let paneID: String
    let isConnected: Bool
    let onRetry: @MainActor (RetryAgentHandoffDelivery) async throws -> Void
    let onCopy: (@MainActor (UUID) async -> String?)?

    @State private var isRetrying = false
    @State private var retryError: String?
    @State private var copied = false
    @State private var dismissedKey: String?

    public init(
        status: AgentHandoffPaneStatus,
        paneID: String,
        isConnected: Bool,
        onRetry: @escaping @MainActor (RetryAgentHandoffDelivery) async throws -> Void,
        onCopy: (@MainActor (UUID) async -> String?)? = nil
    ) {
        self.status = status
        self.paneID = paneID
        self.isConnected = isConnected
        self.onRetry = onRetry
        self.onCopy = onCopy
    }

    private var dismissalKey: String {
        "\(status.handoffID.uuidString):\(status.status.rawValue):\(status.updatedAt.timeIntervalSinceReferenceDate)"
    }

    private var canDismiss: Bool {
        status.status == .uncertain || status.status == .failed
    }

    private var tintColor: Color {
        switch status.status {
        case .delivering: .accentColor
        case .awaitingDelivery: .orange
        case .uncertain: .orange
        case .failed: .red
        }
    }

    private var headline: String {
        let source = Self.displayName(for: status.sourcePluginID)
        let target = Self.displayName(for: status.targetPluginID)
        let route = source == target ? "\(target) Context Fork" : "Handoff (\(source) → \(target))"
        switch status.status {
        case .delivering:
            return "\(route): Delivering context…"
        case .awaitingDelivery:
            return "\(route): Waiting for terminal input"
        case .uncertain:
            return "\(route): Delivery unconfirmed"
        case .failed:
            return "\(route): Delivery failed"
        }
    }

    public var body: some View {
        if !canDismiss || dismissedKey != dismissalKey {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    leadingIcon
                    VStack(alignment: .leading, spacing: 2) {
                        Text(headline)
                            .font(.caption.weight(.semibold))
                        if let message = status.message, !message.isEmpty {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                    }
                    Spacer(minLength: 8)
                    actionButtons
                }
                if let retryError {
                    Text(retryError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(tintColor.opacity(0.10))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(tintColor.opacity(0.25))
                    .frame(height: 1)
            }
            .onChange(of: status) { _, _ in
                retryError = nil
            }
            .accessibilityIdentifier("agentHandoff.banner")
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        switch status.status {
        case .delivering:
            ProgressView()
                .controlSize(.small)
        case .awaitingDelivery,
             .uncertain:
            Symbols.exclamationmarkTriangle.image
                .foregroundStyle(tintColor)
        case .failed:
            Symbols.exclamationmarkCircleFill.image
                .foregroundStyle(tintColor)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 6) {
            if status.canRetry {
                Button {
                    Task { await retry() }
                } label: {
                    if isRetrying {
                        ProgressView().controlSize(.mini)
                    } else {
                        Label("Retry Delivery", symbol: .paperplaneFill)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isRetrying || !isConnected)
                .accessibilityIdentifier("agentHandoff.retry")
            }
            if let onCopy, status.status != .delivering {
                Button {
                    Task { await copyContext(using: onCopy) }
                } label: {
                    Label(copied ? "Copied" : "Copy Context", symbol: copied ? .checkmark : .docOnDoc)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("agentHandoff.copy")
            }
            if canDismiss {
                Button {
                    dismissedKey = dismissalKey
                } label: {
                    Symbols.xmark.image
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Dismiss banner")
                .accessibilityLabel("Dismiss banner")
                .accessibilityIdentifier("agentHandoff.dismiss")
            }
        }
    }

    private func retry() async {
        guard !isRetrying, status.canRetry else { return }
        isRetrying = true
        retryError = nil
        defer { isRetrying = false }
        do {
            try await onRetry(RetryAgentHandoffDelivery(handoffID: status.handoffID, paneID: paneID))
        } catch {
            retryError = error.localizedDescription
        }
    }

    private func copyContext(using provider: @MainActor (UUID) async -> String?) async {
        guard let text = await provider(status.handoffID), !text.isEmpty else {
            retryError = "Handoff context is no longer available to copy."
            return
        }
        retryError = nil
        #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        #elseif os(iOS)
            UIPasteboard.general.string = text
        #endif
        copied = true
        try? await Task.sleep(for: .seconds(2))
        copied = false
    }

    static func displayName(for pluginID: String) -> String {
        switch pluginID {
        case "codex": "Codex"
        case "claude-code": "Claude Code"
        case "antigravity": "Antigravity"
        case "traex": "Traex"
        case "pi": "Pi"
        case "opencode": "OpenCode"
        default: pluginID
        }
    }
}

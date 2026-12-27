import SwiftUI

/// Unread quota recoveries stay visible across Dashboard refreshes until the
/// account's notice is marked read or the account disappears from every Host.
@MainActor
public struct DashboardQuotaRecoveryBanner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let store: DashboardStore
    @State private var readFeedbackTrigger = 0

    public init(store: DashboardStore) {
        self.store = store
    }

    public var body: some View {
        Group {
            if !store.quotaRecoveryNotices.isEmpty {
                VStack(spacing: 0) {
                    ForEach(store.quotaRecoveryNotices) { notice in
                        HStack(alignment: .center, spacing: 10) {
                            Symbols.checkmarkCircle.image
                                .foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Quota recovered for \(notice.account)")
                                    .font(.callout.weight(.medium))
                                Text(notice.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button("Mark as Read") {
                                readFeedbackTrigger &+= 1
                                CtrlxMotion.withAnimation(.snappy, reduceMotion: reduceMotion) {
                                    store.markQuotaRecoveryRead(notice.id)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            #if os(iOS)
                                .frame(minHeight: 44)
                            #endif
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .accessibilityIdentifier("dashboardQuotaRecoveryBanner-\(notice.id)")
                        if notice.id != store.quotaRecoveryNotices.last?.id {
                            Divider()
                        }
                    }
                }
                .ctrlxSurface(.banner, cornerRadius: 0)
                .overlay(alignment: .bottom) { Divider() }
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .ctrlxAnimation(.snappy, value: store.quotaRecoveryNotices.map(\.id))
        .sensoryFeedback(.selection, trigger: readFeedbackTrigger)
    }
}

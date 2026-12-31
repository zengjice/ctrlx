import CtrlxServerCore
import CtrlxCommon
import CtrlxNetworking
import SwiftUI

/// Only the compact controls occupy titlebar space; the native toolbar spacer owns the rest.
@MainActor
struct DashboardQuotaToolbar: View {
    let store: DashboardStore
    let openDashboard: () -> Void
    var canPerformLocalAction: ((DashboardAccount) -> Bool)?
    var onSetDefault: ((DashboardAccount) -> Void)?
    var onNewSession: ((DashboardAccount) -> Void)?
    var onRefresh: (() -> Void)?

    @State private var windowWidth: CGFloat = 0
    @State private var hoveredID: DashboardToolbarItem.ID?
    @State private var presentation: Presentation?

    private enum Presentation {
        case summary(DashboardToolbarItem.ID)
        case account(DashboardToolbarItem.ID)
        case overflow(Int)
    }

    static let maxVisibleAccounts = 4
    static let itemSize: CGFloat = 32
    static let itemSpacing: CGFloat = 6
    static let itemStride: CGFloat = itemSize + itemSpacing
    /// Width reserved for the streamlined sidebar toggle, notes/resource controls,
    /// and trailing window chrome after deduplicating toolbar tab lifecycle icons.
    static let reservedToolbarWidth: CGFloat = 680

    static func idealWidth(for total: Int) -> CGFloat {
        guard total > 0 else { return 0 }
        let slots = min(total, maxVisibleAccounts) + (total > maxVisibleAccounts ? 1 : 0)
        return CGFloat(slots) * itemStride - itemSpacing
    }

    static func availableWidth(for total: Int, windowWidth: CGFloat) -> CGFloat {
        min(idealWidth(for: total), max(itemSize, windowWidth - reservedToolbarWidth))
    }

    /// Computes how many quota rings fit inside `availableWidth` in O(1), replacing
    /// `ViewThatFits { ForEach }` which forced multi-pass layout fitting in `NSToolbarItemViewer`.
    static func visibleAccountCount(total: Int, availableWidth: CGFloat) -> Int {
        guard total > 0 else { return 0 }
        if total <= maxVisibleAccounts, availableWidth >= idealWidth(for: total) {
            return total
        }
        let slots = Int(floor((availableWidth + itemSpacing) / itemStride))
        return max(0, min(min(maxVisibleAccounts, total - 1), slots - 1))
    }

    var body: some View {
        if !store.hosts.isEmpty {
            TimelineView(.periodic(from: .now, by: 15)) { _ in
                // Store updates can arrive between timer ticks; judge them against now.
                let now = Date()
                let accounts = DashboardToolbarItem.items(in: store.hosts, at: now)
                if !accounts.isEmpty {
                    let width = Self.availableWidth(for: accounts.count, windowWidth: windowWidth)
                    let count = Self.visibleAccountCount(total: accounts.count, availableWidth: width)
                    let anchorRect = Self.anchorRect(for: presentation, accounts: accounts, visibleCount: count)
                    strip(accounts: accounts, count: count)
                        // AppKit treats a SwiftUI toolbar item's ideal width as fixed. Give it
                        // a bounded width before it decides which native toolbar items to overflow.
                        .frame(width: width, height: Self.itemSize, alignment: .leading)
                        .background(DashboardQuotaPopover(
                            width: $windowWidth,
                            isPresented: Binding(
                                get: { presentation != nil },
                                set: {
                                    if !$0 {
                                        presentation = nil
                                    }
                                }
                            ),
                            anchorRect: anchorRect
                        ) {
                            popover(accounts: accounts, at: now)
                                .padding(16)
                                .frame(width: 340)
                        })
                        .task(id: hoveredID) {
                            if case .account = presentation {
                                return
                            }
                            if case .overflow = presentation {
                                return
                            }
                            presentation = nil
                            guard let hoveredID else {
                                return
                            }
                            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                            guard case nil = presentation else { return }
                            presentation = .summary(hoveredID)
                        }
                        .onDisappear {
                            presentation = nil
                            hoveredID = nil
                        }
                }
            }
        }
    }

    private static func anchorRect(
        for presentation: Presentation?,
        accounts: [DashboardToolbarItem],
        visibleCount: Int
    ) -> CGRect? {
        guard let presentation else { return nil }
        let slotIndex: Int?
        switch presentation {
        case let .summary(id),
             let .account(id):
            slotIndex = accounts.prefix(visibleCount).firstIndex(where: { $0.id == id })
        case .overflow:
            slotIndex = visibleCount < accounts.count ? visibleCount : nil
        }
        guard let slotIndex else { return nil }
        return CGRect(x: CGFloat(slotIndex) * itemStride, y: 0, width: itemSize, height: itemSize)
    }

    private func strip(accounts: [DashboardToolbarItem], count: Int) -> some View {
        HStack(spacing: 6) {
            ForEach(accounts.prefix(count)) { item in
                Button { presentation = .account(item.id) } label: {
                    DashboardQuotaRing(item: item.representative)
                        .frame(width: 32, height: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.ctrlxPressable(pressedScale: 0.92, showsHoverHighlight: true, cornerRadius: CtrlxCornerRadius.xs))
                .accessibilityLabel(item.title)
                .accessibilityValue(item.representative.remaining.map { "\(Int($0))% remaining" } ?? "Quota unavailable")
                .accessibilityIdentifier("dashboard-quota-\(item.isProviderGroup ? item.representative.account.pluginID : item.representative.account.id)")
                .onHover { inside in
                    if inside {
                        hoveredID = item.id
                    } else if hoveredID == item.id {
                        hoveredID = nil
                    }
                }
            }
            if count < accounts.count {
                Button { presentation = .overflow(count) } label: {
                    Group {
                        if count == 0 {
                            Symbols.gaugeWithDotsNeedle50percent.image
                        } else {
                            Text("+\(accounts.count - count)").font(.caption.monospacedDigit())
                        }
                    }
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(.rect)
                }
                .buttonStyle(.ctrlxPressable(pressedScale: 0.92, showsHoverHighlight: true, cornerRadius: CtrlxCornerRadius.xs))
                .help("More account quotas")
                .accessibilityLabel("More account quotas")
                .accessibilityIdentifier("dashboard-quota-overflow")
            }
        }
    }

    @ViewBuilder
    private func popover(accounts: [DashboardToolbarItem], at now: Date) -> some View {
        switch presentation {
        case let .summary(id),
             let .account(id):
            if let item = accounts.first(where: { $0.id == id }) {
                Group {
                    if item.isProviderGroup {
                        providerCard(item: item, at: now)
                    } else {
                        let localAccount = item.representative.localAccount
                        let canActLocally = localAccount.map { canPerformLocalAction?($0) ?? true } ?? false
                        DashboardQuotaCard(
                            item: item.representative,
                            at: now,
                            compact: isSummary,
                            onSetDefault: (canActLocally ? localAccount : nil).flatMap { local in
                                onSetDefault.map { handler in
                                    {
                                        presentation = nil
                                        handler(local)
                                    }
                                }
                            },
                            onNewSession: (canActLocally ? localAccount : nil).flatMap { local in
                                onNewSession.map { handler in
                                    {
                                        presentation = nil
                                        handler(local)
                                    }
                                }
                            },
                            onRefresh: onRefresh
                        ) {
                            presentation = nil
                            openDashboard()
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(isSummary ? "dashboard-quota-summary" : "dashboard-quota-detail")
            } else {
                Text("Account no longer available")
            }
        case let .overflow(start):
            VStack(alignment: .leading, spacing: 12) {
                Text("Account quotas").font(.headline)
                if accounts.isEmpty {
                    Text(store.isRefreshing ? "Reading account information…" : "Account information unavailable")
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(accounts.dropFirst(min(start, accounts.count))) { item in
                            Button { presentation = .account(item.id) } label: {
                                HStack(spacing: 10) {
                                    DashboardQuotaRing(item: item.representative)
                                    VStack(alignment: .leading) {
                                        Text(item.representative.account.providerName).font(.headline)
                                        Text(item.isProviderGroup ? "Account identity unverified" : item.representative.account.label)
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(item.representative.remaining.map { "\(Int($0))%" } ?? "—").monospacedDigit()
                                }
                                .padding(6)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("dashboard-quota-list-\(item.isProviderGroup ? item.representative.account.pluginID : item.representative.account.id)")
                        }
                    }
                }
                .frame(maxHeight: 280)
                Button("Open Dashboard") { presentation = nil
                    openDashboard()
                }
            }
        case nil:
            EmptyView()
        }
    }

    private func providerCard(item: DashboardToolbarItem, at now: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.representative.account.providerName).font(.headline)
            Text("Account identity unverified. Quotas are shown separately for each Host configuration.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(item.accounts) { account in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(account.group.sources.map(\.host.name).joined(separator: ", ")).font(.subheadline.bold())
                            DashboardQuotaCard(item: account, at: now, compact: isSummary, standalone: false) { }
                            Divider()
                        }
                    }
                }
            }
            .frame(maxHeight: isSummary ? 220 : 380)
            if !isSummary {
                Button("Open Dashboard") { presentation = nil
                    openDashboard()
                }
            }
        }
    }

    private var isSummary: Bool {
        if case .summary = presentation {
            return true
        }
        return false
    }
}

private struct DashboardQuotaRing: View {
    let item: DashboardToolbarAccount

    var body: some View {
        ZStack {
            Circle().stroke(.secondary.opacity(0.2), lineWidth: 2.5)
            if let remaining = item.remaining {
                if remaining == 0 {
                    Circle().stroke(.red, lineWidth: 2.5)
                } else {
                    Circle().trim(from: 0, to: remaining / 100)
                        .stroke(item.level.color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            } else {
                Circle().stroke(.secondary, style: StrokeStyle(lineWidth: 2, dash: [2, 3]))
            }
            if item.account.pluginID == "codex" || item.account.pluginID == "claude-code" {
                Image(item.account.pluginID == "codex" ? "quota-openai" : "quota-claude", bundle: .module)
                    .resizable().scaledToFit().frame(width: 18, height: 18)
            } else {
                Text(String(item.account.providerName.prefix(1)))
                    .font(.caption.bold())
            }
        }
        .frame(width: 28, height: 28)
    }
}

private struct DashboardQuotaCard: View {
    let item: DashboardToolbarAccount
    let at: Date
    let compact: Bool
    var standalone = true
    var onSetDefault: (() -> Void)?
    var onNewSession: (() -> Void)?
    var onRefresh: (() -> Void)?
    let openDashboard: () -> Void

    private var headerTitle: String {
        let alias = item.account.configurationLabel
        if !alias.isEmpty && alias != "Default" && alias != item.account.label {
            return "\(item.account.providerName) · \(alias)"
        }
        return item.account.providerName
    }

    private static func formatCredits(_ credits: DashboardCredits) -> String {
        var parts: [String] = []
        if credits.unlimited {
            parts.append("Extra credits: unlimited")
        } else if let balance = credits.balance, !balance.isEmpty {
            parts.append("Extra credits: \(balance)")
        }
        if let count = credits.resetCreditsAvailableCount {
            parts.append("Reset credits: \(count) available")
        } else if let resetText = credits.resetCredits, !resetText.isEmpty {
            parts.append("Reset credits: \(resetText)")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                DashboardQuotaRing(item: item)
                VStack(alignment: .leading, spacing: 3) {
                    Text(headerTitle).font(.headline)
                    Text(item.account.label).font(.subheadline).textSelection(.enabled)
                }
            }
            if let status = item.status {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(item.account.windows) { window in
                let remaining = window.remainingPercent(at: at)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(window.title)
                        Spacer()
                        Text(remaining.map { "\(Int($0))% remaining" } ?? "Waiting for update")
                            .monospacedDigit()
                    }
                    if !compact {
                        if let remaining {
                            ProgressView(value: remaining, total: 100)
                                .tint(item.remaining == nil ? .secondary : item.level.color)
                        }
                        if let reset = window.resetsAt {
                            Text(reset > at ? "Resets \(reset.formatted(.relative(presentation: .named)))" : "Reset passed · Waiting for update")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.subheadline)
            }
            if !compact {
                if let credits = item.account.credits {
                    let creditSummary = Self.formatCredits(credits)
                    if !creditSummary.isEmpty {
                        Text(creditSummary)
                            .font(.caption)
                    }
                }
                if standalone {
                    Divider()
                    ForEach(item.group.sources.indices, id: \.self) { index in
                        let source = item.group.sources[index]
                        HStack {
                            Text(source.host.name)
                            Spacer()
                            Text(source.host.isConnected ? "Online" : "Offline")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let date = item.observedAt {
                Text("Last observed \(date.formatted(.relative(presentation: .named)))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !compact, standalone {
                HStack(spacing: 8) {
                    if let onNewSession {
                        Button("New Session", action: onNewSession)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    if let onSetDefault {
                        Button("Set Default", action: onSetDefault)
                            .controlSize(.small)
                    }
                    if let onRefresh {
                        Button {
                            onRefresh()
                        } label: {
                            Symbols.arrowClockwise.image
                        }
                        .controlSize(.small)
                        .help("Refresh quotas")
                        .accessibilityLabel("Refresh quotas")
                    }
                    Spacer()
                    Button("Dashboard", action: openDashboard)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
        }
    }
}

private extension DashboardToolbarAccount.Level {
    var color: Color {
        switch self {
        case .normal: .green
        case .warning: .orange
        case .low: .red
        case .unknown: .secondary
        }
    }
}

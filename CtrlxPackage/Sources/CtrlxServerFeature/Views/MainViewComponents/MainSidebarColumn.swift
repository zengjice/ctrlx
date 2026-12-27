import CtrlxCommon
import SwiftUI

/// Non-observed frame cache for drag hit-testing so `.onGeometryChange` updates
/// never trigger SwiftUI body invalidations during scrolling, layout, or tab swaps.
@MainActor
final class SidebarFrameCache {
    var frames: [String: CGRect] = [:]
}

/// Reference-backed per-window sidebar visibility state so already-running async
/// tasks (`duplicate` / `delete` / polling) observe live `.detailOnly` collapse
/// instead of reading a stale value snapshot captured from `MainView`.
@MainActor
@Observable
final class MainSidebarVisibilityState {
    var isVisible = true
}

/// Hosts the Mac main-window left sidebar switcher (`Rooms` / `Workflows`) in its
/// own observation scope and keeps visited tabs mounted so switching never tears
/// down `NSOutlineView`, mutates `NSWindow.toolbar`, invalidates `MainView.body`,
/// or re-evaluates either the Rooms list or Workflows list.
@MainActor
struct MainSidebarColumn<RoomsContent: View, WorkflowsContent: View>: View {
    let coordinator: AppCoordinator
    let visibilityState: MainSidebarVisibilityState
    let workflowSummary: () -> WorkflowEntrySummary
    let ensureWorkflowsRoute: () -> Void
    private let roomsContent: ObservationScope<RoomsContent>
    private let workflowsContent: ObservationScope<WorkflowsContent>

    init(
        coordinator: AppCoordinator,
        visibilityState: MainSidebarVisibilityState = MainSidebarVisibilityState(),
        workflowSummary: @escaping () -> WorkflowEntrySummary,
        ensureWorkflowsRoute: @escaping () -> Void,
        @ViewBuilder rooms: @escaping () -> RoomsContent,
        @ViewBuilder workflows: @escaping () -> WorkflowsContent
    ) {
        self.coordinator = coordinator
        self.visibilityState = visibilityState
        self.workflowSummary = workflowSummary
        self.ensureWorkflowsRoute = ensureWorkflowsRoute
        self.roomsContent = ObservationScope(content: rooms)
        self.workflowsContent = ObservationScope(content: workflows)
    }

    var body: some View {
        VStack(spacing: 0) {
            MainSidebarTabBar(
                coordinator: coordinator,
                workflowSummary: workflowSummary,
                ensureWorkflowsRoute: ensureWorkflowsRoute
            )
            Divider()
            ZStack {
                roomsContent
                    .ctrlxScrollEdgeEffect(for: .top)
                    .modifier(SidebarTabLayerVisibility(coordinator: coordinator, tab: .rooms))

                LazyWorkflowsSidebarLayer(
                    coordinator: coordinator,
                    visibilityState: visibilityState,
                    workflowsContent: workflowsContent
                )
            }
            .clipped()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

@MainActor
private struct SidebarTabLayerVisibility: ViewModifier {
    let coordinator: AppCoordinator
    let tab: AppCoordinator.MainSidebarTab

    func body(content: Content) -> some View {
        let isActive = coordinator.mainSidebarTab == tab
        // Move inactive sidebar layers outside the clipped frame instead of
        // toggling `.allowsHitTesting`, which triggers ~25 ms AppKit
        // NSOutlineView layout churn across mounted Lists on every tab swap.
        content
            .opacity(isActive ? 1 : 0)
            .zIndex(isActive ? 1 : 0)
            .offset(x: isActive ? 0 : -10_000)
            .accessibilityHidden(!isActive)
    }
}

@MainActor
private struct LazyWorkflowsSidebarLayer<WorkflowsContent: View>: View {
    let coordinator: AppCoordinator
    let visibilityState: MainSidebarVisibilityState
    let workflowsContent: ObservationScope<WorkflowsContent>
    @State private var hasMounted = false

    var body: some View {
        ZStack {
            if hasMounted {
                workflowsContent
                    .ctrlxScrollEdgeEffect(for: .top)
                    .modifier(SidebarTabLayerVisibility(coordinator: coordinator, tab: .workflows))
            }
        }
        .background {
            if !hasMounted {
                WorkflowsFirstVisitObserver(coordinator: coordinator, visibilityState: visibilityState) {
                    hasMounted = true
                }
            }
        }
    }
}

@MainActor
private struct WorkflowsFirstVisitObserver: View {
    let coordinator: AppCoordinator
    let visibilityState: MainSidebarVisibilityState
    let onFirstVisit: () -> Void

    var body: some View {
        let isWorkflows = visibilityState.isVisible && coordinator.mainSidebarTab == .workflows
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: isWorkflows, initial: true) { _, active in
                if active {
                    onFirstVisit()
                }
            }
    }
}

@MainActor
private struct MainSidebarTabBar: View {
    let coordinator: AppCoordinator
    let workflowSummary: () -> WorkflowEntrySummary
    let ensureWorkflowsRoute: () -> Void

    var body: some View {
        let activeTab = coordinator.mainSidebarTab
        let summary = workflowSummary()
        HStack(spacing: 4) {
            tabButton(
                title: "Rooms",
                symbol: .rectangleStack,
                isSelected: activeTab == .rooms,
                badgeCount: 0,
                badgeColor: .accentColor,
                identifier: "main-sidebar-tab-rooms"
            ) {
                coordinator.mainSidebarTab = .rooms
            }
            tabButton(
                title: "Workflows",
                symbol: .flowchart,
                isSelected: activeTab == .workflows,
                badgeCount: summary.badgeCount,
                badgeColor: summary.hasAttention ? .orange : .accentColor,
                identifier: "main-sidebar-tab-workflows"
            ) {
                ensureWorkflowsRoute()
                coordinator.mainSidebarTab = .workflows
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func tabButton(
        title: String,
        symbol: Symbols,
        isSelected: Bool,
        badgeCount: Int,
        badgeColor: Color,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                symbol.image
                    .font(.caption.weight(.medium))
                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                if badgeCount > 0 {
                    Text(badgeCount > 99 ? "99+" : String(badgeCount))
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .foregroundStyle(.white)
                        .background(badgeColor, in: .capsule)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: CtrlxCornerRadius.xs, style: .continuous)
            )
            .contentShape(Rectangle())
            .ctrlxAnimation(.snappy, value: isSelected, skipWhenReduced: true)
        }
        .buttonStyle(.ctrlxPressable(pressedScale: 0.97, showsHoverHighlight: true, cornerRadius: CtrlxCornerRadius.xs))
        .accessibilityIdentifier(identifier)
    }
}

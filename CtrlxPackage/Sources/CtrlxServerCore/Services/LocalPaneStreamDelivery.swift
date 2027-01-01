import CtrlxNetworking
import Foundation

/// Only this subscriber waits for AppKit. Overflow requests the shared snapshot
/// boundary; terminal byte delivery to other subscribers never waits for drawing.
@TerminalIOActor
final package class LocalPaneStreamDelivery {
    private enum Event: Sendable {
        case data(Data)
        case dimensions(Int, Int)
        case reset(PaneStreamManager.SubscriptionResult)
        case failure(any Error)
    }

    private let onData: @MainActor @Sendable (Data) -> Bool
    private let onDimensions: @MainActor @Sendable (Int, Int) -> Void
    private let onReset: @MainActor @Sendable (Result<PaneStreamManager.SubscriptionResult, Error>) -> Void
    private var pending: [Event] = []
    private var pendingBytes = 0
    private var generation = UUID()
    private var recovering = false
    private var worker: Task<Void, Never>?
    private var activated = false
    private var stopped = false
    package var requestResync: (() -> Void)?

    package nonisolated init(
        onData: @escaping @MainActor @Sendable (Data) -> Bool,
        onDimensions: @escaping @MainActor @Sendable (Int, Int) -> Void,
        onReset: @escaping @MainActor @Sendable (Result<PaneStreamManager.SubscriptionResult, Error>) -> Void
    ) {
        self.onData = onData
        self.onDimensions = onDimensions
        self.onReset = onReset
    }

    package func data(_ bytes: Data) {
        guard !stopped, !recovering else { return }
        guard pendingBytes + bytes.count <= 512 * 1_024, pending.count < 128 else {
            recover()
            return
        }
        pending.append(.data(bytes))
        pendingBytes += bytes.count
        start()
    }

    private func recover() {
        guard !recovering, !stopped else { return }
        pending.removeAll()
        pendingBytes = 0
        recovering = true
        requestResync?()
    }

    package func dimensions(_ width: Int, _ height: Int) {
        guard !stopped else { return }
        pending.removeAll {
            if case .dimensions = $0 {
                true
            } else {
                false
            }
        }
        pending.append(.dimensions(width, height))
        start()
    }

    package func reset(_ result: Result<PaneStreamManager.SubscriptionResult, Error>) {
        guard !stopped else { return }
        pending.removeAll()
        pendingBytes = 0
        generation = UUID()
        recovering = false
        switch result {
        case let .success(snapshot): pending.append(.reset(snapshot))
        case let .failure(error): recovering = true
            pending.append(.failure(error))
        }
        start()
    }

    private func start() {
        guard activated, !stopped, worker == nil else { return }
        // A terminal failure removes the subscription's last owner before
        // this task starts. Retain delivery until the queued callback finishes.
        worker = Task { await self.drain() }
    }

    package var isActivated: Bool {
        activated
    }

    package func activate() {
        activated = true
        start()
    }

    package func stop() {
        stopped = true
        generation = UUID()
        pending.removeAll()
        pendingBytes = 0
        worker?.cancel()
    }

    @MainActor
    private func deliver(_ event: Event, waiting: HostPerformanceMetrics.Sample?) -> Bool {
        guard !Task.isCancelled else { return true }
        let metrics = HostPerformanceMetrics.shared
        metrics.record(.localDisplayMainActorWait, since: waiting)
        let delivering = metrics.begin()
        defer { metrics.record(.localDisplayCallback, since: delivering) }
        switch event {
        case let .data(bytes): return onData(bytes)
        case let .dimensions(width, height): onDimensions(width, height)
        case let .reset(snapshot): onReset(.success(snapshot))
        case let .failure(error): onReset(.failure(error))
        }
        return true
    }

    private func drain() async {
        while !stopped, !pending.isEmpty, !Task.isCancelled {
            let event = pending.removeFirst()
            if case let .data(bytes) = event {
                pendingBytes -= bytes.count
            }
            let waiting = HostPerformanceMetrics.shared.begin()
            let epoch = generation
            let accepted = await deliver(event, waiting: waiting)
            guard !stopped, !Task.isCancelled else { break }
            if generation == epoch {
                if case .failure = event {
                    stop()
                    break
                }
                if !accepted {
                    recover()
                }
            }
        }
        worker = nil
    }
}

package extension PaneStreamManager {
    @MainActor
    func subscribeLocal(
        paneId: String, target: String, expectedWorkspacePane: WorkspacePaneIdentity?,
        onData: @escaping @MainActor @Sendable (Data) -> Bool,
        onDimensionChange: @escaping @MainActor @Sendable (Int, Int) -> Void,
        onResync: @escaping @MainActor @Sendable (Result<SubscriptionResult, Error>) -> Void
    ) async throws -> SubscriptionResult {
        let delivery = LocalPaneStreamDelivery(onData: onData, onDimensions: onDimensionChange, onReset: onResync)
        return try await subscribeLocal(paneId: paneId, target: target, expected: expectedWorkspacePane, delivery: delivery)
    }

    private func subscribeLocal(paneId: String, target: String, expected: WorkspacePaneIdentity?, delivery: LocalPaneStreamDelivery) async throws -> SubscriptionResult {
        let result = try await subscribe(paneId: paneId, target: target, expectedWorkspacePane: expected, onData: {
            delivery.data($0)
        }, onDimensionChange: {
            delivery.dimensions($0, $1)
        }, onResync: {
            delivery.reset($0)
        })
        delivery.requestResync = { [weak self] in self?.requestLocalResync(subscriptionId: result.subscriptionId) }
        localDeliveries[result.subscriptionId] = delivery
        return result
    }

    func activateLocalSubscription(_ id: UUID) {
        if let delivery = localDeliveries[id] {
            delivery.activate()
        } else if let failed = pendingFailedLocalDeliveries.removeValue(forKey: id) {
            failed.activate()
        }
    }
}

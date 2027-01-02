#if os(macOS)
    import CtrlxCore
    import CtrlxNetworking
    import Foundation
    import Logging
    import os.lock

    /// Orders a new subscriber's bootstrap as one terminal byte stream:
    /// authoritative snapshot first, then every increment observed while that
    /// snapshot was being captured. Nothing reaches `onData` until `finish`
    /// makes the subscription live.
    package struct PaneSubscriptionBootstrap {
        private enum State: Equatable {
            case beforeSnapshotBoundary
            case afterSnapshotBoundary
            case live
        }

        private var bufferedData = Data()
        private var state = State.beforeSnapshotBoundary

        package var isCollecting: Bool {
            state != .live
        }

        package var hasSnapshotBoundary: Bool {
            state == .afterSnapshotBoundary
        }

        /// Returns data only after the bootstrap has finished. While collecting,
        /// the bytes are retained for the initial payload instead.
        package mutating func route(_ data: Data) -> Data? {
            guard !data.isEmpty else { return nil }
            guard state == .live else {
                bufferedData.append(data)
                return nil
            }
            return data
        }

        /// Drops bytes emitted before the capture completed. They are already
        /// represented by the authoritative snapshot and must never be replayed.
        package mutating func markSnapshotBoundary() {
            guard state == .beforeSnapshotBoundary else { return }
            bufferedData.removeAll(keepingCapacity: true)
            state = .afterSnapshotBoundary
        }

        /// A pane-wide recovery replaces this private gate with its own boundary.
        package mutating func discardForSharedResync() {
            bufferedData.removeAll(keepingCapacity: false)
            state = .live
        }

        /// Completes the bootstrap as snapshot followed only by bytes emitted
        /// after the ordered control-mode boundary.
        package mutating func finish(with snapshot: Data) -> Data {
            precondition(state == .afterSnapshotBoundary)
            var result = snapshot
            result.append(bufferedData)
            bufferedData.removeAll(keepingCapacity: false)
            state = .live
            return result
        }
    }

    /// Describes the single authoritative snapshot boundary created by a real
    /// pane-size change. Keeping this decision beside the shared reader makes
    /// every consumer (local Mac mirrors and relay viewers) cross the same
    /// boundary instead of repairing its own SwiftTerm instance independently.
    package struct PaneDimensionResyncBoundary: Equatable {
        package let width: Int
        package let height: Int
        package let subscriptionIds: Set<UUID>

        package init?(
            currentWidth: Int,
            currentHeight: Int,
            newWidth: Int,
            newHeight: Int,
            subscriptionIds: Set<UUID>
        ) {
            guard currentWidth != newWidth || currentHeight != newHeight else { return nil }
            self.width = newWidth
            self.height = newHeight
            self.subscriptionIds = subscriptionIds
        }
    }

    /// Pending pane-wide snapshot requests. `take` removes the current round
    /// before capture starts, so an identical subscriber requesting another
    /// resync during that capture is retained for the next round.
    package struct PaneResyncRequestQueue {
        private var subscriptionIdsByPane: [String: Set<UUID>] = [:]

        package mutating func request(paneId: String, subscriptionIds: Set<UUID>) {
            guard !subscriptionIds.isEmpty else { return }
            subscriptionIdsByPane[paneId, default: []].formUnion(subscriptionIds)
        }

        package mutating func remove(subscriptionId: UUID, paneId: String) {
            subscriptionIdsByPane[paneId]?.remove(subscriptionId)
            if subscriptionIdsByPane[paneId]?.isEmpty == true {
                subscriptionIdsByPane.removeValue(forKey: paneId)
            }
        }

        package mutating func take(paneId: String) -> Set<UUID> {
            subscriptionIdsByPane.removeValue(forKey: paneId) ?? []
        }

        package func hasRequests(paneId: String) -> Bool {
            subscriptionIdsByPane[paneId]?.isEmpty == false
        }

        package mutating func discard(paneId: String) {
            subscriptionIdsByPane.removeValue(forKey: paneId)
        }

        package mutating func removeAll() {
            subscriptionIdsByPane.removeAll()
        }
    }

    /// Coalesces concurrent attempts to start the same pane reader.
    ///
    /// Pane discovery and a newly-created terminal view can observe an unknown
    /// pane at the same time. Starting two readers would make both instances
    /// replace the same tmux `pipe-pane` and FIFO, leaving one retained reader
    /// permanently disconnected. TerminalIOActor isolation makes a task table enough;
    /// no lock or second actor is needed.
    @TerminalIOActor
    final package class PaneReaderStartGate {
        private struct Flight {
            package let token: UUID
            package let task: Task<Bool, Never>
        }

        private var flights: [String: Flight] = [:]

        package func run(
            paneId: String,
            operation: @escaping @TerminalIOActor () async -> Bool
        ) async -> Bool {
            if let flight = flights[paneId] {
                return await flight.task.value
            }

            let token = UUID()
            let task = Task { await operation() }
            flights[paneId] = Flight(token: token, task: task)

            let result = await task.value
            if flights[paneId]?.token == token {
                flights.removeValue(forKey: paneId)
            }
            return result
        }

        package func cancelAll() async {
            let active = Array(flights.values)
            flights.removeAll()
            for flight in active {
                flight.task.cancel()
            }
            for flight in active {
                _ = await flight.task.value
            }
        }
    }

    /// Owns pane snapshots/live output plus one scan-only OSC reader per pane.
    ///
    /// Terminal content has exactly one source: the tmux control connection.
    /// The persistent FIFO reader never forwards terminal bytes; it only parses
    /// notifications, titles, clipboard updates, and progress events.
    ///
    /// Usage:
    /// 1. Call `subscribe(paneId:target:...)` to get a subscription ID.
    /// 2. Data and dimension changes flow to your callbacks.
    /// 3. Call `unsubscribe(_:)` when done.
    /// 4. Control output is disabled when the last subscriber leaves.
    @Observable
    @TerminalIOActor
    final public class PaneStreamManager: PipePaneReaderDelegate {
        // MARK: - Types

        /// A subscription to a pane stream
        private struct Subscription {
            package let id: UUID
            package let paneId: String
            package let maximumSnapshotScrollbackLineLimit: Int?
            package let expectedWorkspacePane: WorkspacePaneIdentity?
            package let onData: @TerminalIOActor (Data) -> Void
            package let onDimensionChange: (@TerminalIOActor (Int, Int) -> Void)?
            package let onTitleChange: (@TerminalIOActor (String) -> Void)?
            package let onNotification: (@TerminalIOActor (TerminalStreamMessage.TerminalNotification) -> Void)?
            package let onClipboard: (@TerminalIOActor (String) -> Void)?
            package let onResync: (@TerminalIOActor (Result<SubscriptionResult, Error>) -> Void)?
            package var bootstrap = PaneSubscriptionBootstrap()
        }

        /// Per-pane state owned by the manager.
        ///
        /// One context exists for every known pane regardless of subscriber
        /// count. Dimensions live here so they can be queried for a pane that
        /// doesn't (yet) have a subscriber.
        private struct ReaderContext {
            package let reader: PipePaneReader
            package let serverID: String
            package var workspaceIdentity: WorkspacePaneIdentity?
            package var target: String
            package var sessionName: String
            package var width: Int
            package var height: Int
            package var subscriberIds: Set<UUID>
            /// Last stabilized terminal title detected via OSC 0/2 or seeded from tmux's
            /// `pane_title`. Cleared only when the reader is torn down.
            package var terminalTitle: String?
            /// Last title published downstream to `onTitleChange` / subscribers.
            package var lastPublishedTitle: String?
            /// Whether a newer title arrived during the trailing-edge throttle window.
            package var hasPendingTitle = false
            /// Subscriber to exclude if every pending title update came from it.
            package var pendingTitleExcluding: UUID?
            /// Whether `controlClientManager.registerPaneDimensions` has been
            /// called for this pane. Registered on first subscriber so the
            /// dimension-change callback is wired before any subscriber needs
            /// it; unregistered when the reader is torn down.
            package var hasRegisteredDimensions: Bool
        }

        // MARK: - Properties

        private let logger = Logger(label: "com.jicezeng.ctrlx.panestreammanager")
        private let tmuxService: TmuxService
        private let controlClientManager: TmuxControlClientManager
        @ObservationIgnored private nonisolated let scrollbackLineLimit: OSAllocatedUnfairLock<Int>
        private let fifoDirectory: URL
        private let titlePublishInterval: Duration
        private let titleClock: any Clock<Duration>
        private var titleCooldownTasks: [String: Task<Void, Never>] = [:]

        private var configuredScrollbackLineLimit: Int {
            TerminalScrollbackPolicy.normalizedLineLimit(scrollbackLineLimit.withLock { $0 })
        }

        private func resolvedSnapshotScrollbackLineLimit(maximum: Int?) -> Int {
            TerminalScrollbackPolicy.snapshotLineLimit(
                configuredLineLimit: configuredScrollbackLineLimit,
                maximumSnapshotLineLimit: maximum
            )
        }

        /// Active per-pane state keyed by paneId. One entry per known pane.
        private var readers: [String: ReaderContext] = [:]

        /// All subscriptions keyed by subscription ID
        private struct LocalRecovery {
            package let token: UUID
            package let task: Task<Void, Never>
        }

        private var localRecoveries: [UUID: LocalRecovery] = [:]
        package var localDeliveries: [UUID: LocalPaneStreamDelivery] = [:]
        package var pendingFailedLocalDeliveries: [UUID: LocalPaneStreamDelivery] = [:]

        private var subscriptions: [UUID: Subscription] = [:]

        /// Task for periodic pane discovery (needed to detect new tmux sessions)
        private var paneRefreshTask: Task<Void, Never>?

        /// Per-pane single-flight for reader startup. Without this, an on-demand
        /// subscribe can race pane discovery and both replace the same FIFO.
        private let readerStartGate = PaneReaderStartGate()

        /// Overload recovery is coalesced per pane. While a snapshot is being
        /// captured, incremental callbacks are suppressed and the reader buffers
        /// the post-snapshot boundary for an ordered flush.
        private var pendingResyncRequests = PaneResyncRequestQueue()
        private var resyncTasks: [String: Task<Void, Never>] = [:]
        private var resyncingPaneIds: Set<String> = []
        private var resyncBootstraps: [String: PaneSubscriptionBootstrap] = [:]

        /// A terminated FIFO is restarted in place so existing subscriptions,
        /// dimensions, and title state remain authoritative. One recovery task
        /// per pane also prevents a burst of EOF/error callbacks from launching
        /// competing `pipe-pane` commands.
        private var readerRecoveryTasks: [String: Task<Void, Never>] = [:]

        /// `disconnectAll` is terminal for this manager. Keep late callbacks
        /// from restarting readers while shutdown drains in-flight work.
        private var isShuttingDown = false

        /// Global notification handler — called for any notification on any pane,
        /// regardless of which subscribers are active. Used by macOS to show desktop notifications.
        private var onNotification: (@MainActor @Sendable (String, TerminalStreamMessage.TerminalNotification) -> Void)?

        /// Global title change handler — called whenever a title is detected on
        /// any pane. Parameters: (paneId, target, title).
        private var onTitleChange: (@MainActor @Sendable (String, String, String) -> Void)?

        /// Global progress handler — called for any `OSC 9;4` progress update on any pane.
        /// `.removed` means progress is cleared. Used to drive the sidebar progress bar.
        private var onProgress: (@MainActor @Sendable (String, TerminalProgressState) -> Void)?
        private var onCodexStartupHookReview: (@MainActor @Sendable (String) async -> Void)?

        package func setOnCodexStartupHookReview(_ callback: @escaping @MainActor @Sendable (String) async -> Void) {
            onCodexStartupHookReview = callback
        }

        public func setOnNotification(_ callback: @escaping @MainActor @Sendable (String, TerminalStreamMessage.TerminalNotification) -> Void) {
            onNotification = callback
        }

        public func setOnTitleChange(_ callback: @escaping @MainActor @Sendable (String, String, String) -> Void) {
            onTitleChange = callback
        }

        public func setOnProgress(_ callback: @escaping @MainActor @Sendable (String, TerminalProgressState) -> Void) {
            onProgress = callback
        }

        // MARK: - Public State

        /// Pane IDs that currently have at least one active subscriber (mirror or relay viewer).
        public var activeStreamPaneIds: [String] {
            readers.compactMap { $0.value.subscriberIds.isEmpty ? nil : $0.key }
        }

        /// Whether a pane has at least one active subscriber.
        public func hasActiveStream(paneId: String) -> Bool {
            guard let context = readers[paneId] else { return false }
            return !context.subscriberIds.isEmpty
        }

        /// Get current dimensions for a pane.
        public func dimensions(for paneId: String) -> (width: Int, height: Int)? {
            guard let context = readers[paneId] else { return nil }
            return (context.width, context.height)
        }

        /// Get the last published terminal title for a pane.
        ///
        /// Exposes `lastPublishedTitle` rather than an unthrottled pending
        /// title so subscribers joining mid-cooldown stay consistent with
        /// trailing-edge deduplication.
        public func terminalTitle(for paneId: String) -> String? {
            readers[paneId]?.lastPublishedTitle
        }

        /// Sends interactive input through the pane's existing control client.
        /// Returns `false` when the reader or connection is not ready so the caller
        /// can safely use the process-based tmux fallback.
        package func sendKeystrokesIfConnected(
            paneId: String,
            keys: [TmuxKey],
            onFirstCommandWritten: (@Sendable () -> Void)? = nil,
            expectedWorkspacePane: WorkspacePaneIdentity? = nil
        ) async throws -> Bool {
            guard let context = readers[paneId] else { return false }
            return try await controlClientManager.sendKeystrokesIfConnected(
                paneId: paneId,
                sessionName: context.sessionName,
                keys: keys,
                onFirstCommandWritten: onFirstCommandWritten,
                expectedWorkspacePane: expectedWorkspacePane
            )
        }

        /// Raw mouse input uses the same existing session connection as keys.
        /// Only `false` permits the caller to use the process fallback.
        package func sendRawBytesIfConnected(
            paneId: String,
            data: Data,
            onFirstCommandWritten: (@Sendable () -> Void)? = nil,
            expectedWorkspacePane: WorkspacePaneIdentity? = nil
        ) async throws -> Bool {
            guard let context = readers[paneId] else { return false }
            return try await controlClientManager.sendRawBytesIfConnected(
                paneId: paneId,
                sessionName: context.sessionName,
                data: data,
                onFirstCommandWritten: onFirstCommandWritten,
                expectedWorkspacePane: expectedWorkspacePane
            )
        }

        /// Known default pane titles to filter out when seeding from tmux state.
        /// Tmux initializes `pane_title` to the system hostname, which may appear
        /// in various forms depending on the system configuration.
        private let defaultPaneTitles: Set<String> = {
            var defaults = Set<String>()
            // Use only `gethostname()` here — a pure syscall. Do NOT call
            // `ProcessInfo.processInfo.hostName`: it resolves the machine's `.local`
            // name, which is a local-network DNS operation (Apple TN3179). On a
            // macOS 15+ machine that hasn't decided Local Network access, that
            // resolution BLOCKS the calling thread until the decision is made — and
            // this property is evaluated synchronously on the main thread during
            // `AppCoordinator.init`, so it would hang app startup (the main-queue
            // NWListener for the E2E test server never binds). `gethostname()` is
            // what tmux uses for the default `pane_title` anyway.
            var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN))
            if
                gethostname(&buffer, buffer.count) == 0,
                let hostname = String(validating: buffer.prefix(while: { $0 != 0 }), as: UTF8.self) {
                defaults.insert(hostname)
                if let dotIndex = hostname.firstIndex(of: ".") {
                    defaults.insert(String(hostname[..<dotIndex]))
                }
            }
            return defaults
        }()

        // MARK: - Initialization

        public nonisolated init(
            tmuxService: TmuxService,
            controlClientManager: TmuxControlClientManager,
            scrollbackLineLimit: Int = TerminalScrollbackPolicy.defaultLineLimit,
            fifoDirectory: URL = FileManager.default.temporaryDirectory,
            titlePublishInterval: Duration = .milliseconds(500),
            titleClock: (any Clock<Duration>)? = nil
        ) {
            self.tmuxService = tmuxService
            self.controlClientManager = controlClientManager
            self.scrollbackLineLimit = OSAllocatedUnfairLock(initialState: scrollbackLineLimit)
            self.fifoDirectory = fifoDirectory
            self.titlePublishInterval = titlePublishInterval
            self.titleClock = titleClock ?? ContinuousClock()
        }

        private var callbacksWired = false
        private func wireCallbacksIfNeeded() {
            guard !callbacksWired else { return }
            callbacksWired = true
            // Wire up dimension changes from control client
            controlClientManager.setOnDimensionChange { [weak self] paneId, width, height, serverID in
                guard let self, self.readers[paneId]?.serverID == serverID else { return }
                self.updateDimensions(paneId: paneId, width: width, height: height)
            }
            controlClientManager.setOnOutput { [weak self] paneId, data, serverID, didExitAlternateScreen in
                guard let self, self.readers[paneId]?.serverID == serverID else { return }
                // capture-pane -a crops the saved grid to the current width.
                // Only tmux can restore the complete normal screen after a
                // resize, so cross an ordered snapshot boundary on exit.
                if didExitAlternateScreen, let context = self.readers[paneId] {
                    self.requestResync(paneId: paneId, subscriptionIds: context.subscriberIds)
                }
                self.handleControlOutput(paneId: paneId, data: data)
            }
            controlClientManager.setOnConnectionReady { [weak self] sessionName, serverID in
                guard let self else { return }
                // A new control connection can miss bytes even when tmux itself
                // survived. Gate resumed output behind an authoritative snapshot.
                for (paneID, reader) in self.readers where reader.sessionName == sessionName && reader.serverID == serverID {
                    self.requestResync(paneId: paneID, subscriptionIds: reader.subscriberIds)
                }
            }
        }

        @MainActor
        package func bindScrollbackPolicy(_ settings: AppSettings) {
            withObservationTracking {
                let value = settings.scrollbackLines
                self.setScrollbackLineLimit(value)
            } onChange: { [weak self, weak settings] in
                Task { @MainActor in
                    guard let self, let settings else { return }
                    self.bindScrollbackPolicy(settings)
                }
            }
        }

        public nonisolated func setScrollbackLineLimit(_ limit: Int) {
            scrollbackLineLimit.withLock { $0 = limit }
        }

        /// Whether a pane title from tmux is a custom title (not a default hostname variant).
        private func isCustomPaneTitle(_ title: String) -> Bool {
            !title.isEmpty && !defaultPaneTitles.contains(title)
        }

        /// Returns a stabilized custom tmux pane title, stripping transient spinner
        /// prefixes before entering reader or UI state.
        private func stabilizedCustomPaneTitle(_ title: String) -> String? {
            guard isCustomPaneTitle(title) else { return nil }
            let stable = TerminalTitleStabilizer.stabilize(title)
            return isCustomPaneTitle(stable) ? stable : nil
        }

        // MARK: - Public API

        /// Result of subscribing to a pane stream
        public struct SubscriptionResult: Sendable {
            /// Subscription ID to use when unsubscribing
            public let subscriptionId: UUID
            /// Initial terminal content (scrollback + visible area)
            public let initialContent: Data
            /// Terminal width in columns
            public let width: Int
            /// Terminal height in rows
            public let height: Int
            /// Maximum history lines the subscriber should retain while streaming.
            /// The initial snapshot may contain fewer historical lines.
            public let scrollbackLineLimit: Int

            public nonisolated init(
                subscriptionId: UUID,
                initialContent: Data,
                width: Int,
                height: Int,
                scrollbackLineLimit: Int = TerminalScrollbackPolicy.defaultLineLimit
            ) {
                self.subscriptionId = subscriptionId
                self.initialContent = initialContent
                self.width = width
                self.height = height
                self.scrollbackLineLimit = TerminalScrollbackPolicy.normalizedLineLimit(scrollbackLineLimit)
            }
        }

        package func validateStreamTarget(paneId: String, expected: WorkspacePaneIdentity?) async throws -> (sessionName: String, serverID: String) {
            let target = try await tmuxService.paneStreamTarget(paneId)
            if let expected {
                guard expected.serverID == target.serverID, expected.paneID == target.persistentPaneID else {
                    throw TmuxError.invalidPane(target: paneId)
                }
            }
            return (target.sessionName, target.serverID)
        }

        /// Subscribe to a pane stream.
        ///
        /// Every subscriber is registered behind a private bootstrap gate before
        /// capture begins. Its initial result is one ordered stream containing
        /// the authoritative snapshot followed by all capture-time increments;
        /// only then does its `onData` callback become live. Existing subscribers
        /// continue receiving output while a later subscriber bootstraps.
        ///
        /// - Parameters:
        ///   - paneId: The pane ID (e.g., "%1")
        ///   - target: The pane target (e.g., "mysession:0.1")
        ///   - onData: Callback for incoming terminal data (live updates only, not initial content)
        ///   - onDimensionChange: Optional callback for dimension changes
        ///   - onTitleChange: Optional callback for terminal title changes
        ///   - onNotification: Optional callback for terminal notifications (OSC 9/777)
        /// - Returns: Subscription result containing ID, initial content, and dimensions
        /// - Throws: If the stream fails to connect
        public func subscribe(
            paneId: String,
            target: String,
            expectedWorkspacePane: WorkspacePaneIdentity? = nil,
            maximumSnapshotScrollbackLineLimit: Int? = nil,
            onData: @escaping @TerminalIOActor (Data) -> Void,
            onDimensionChange: (@TerminalIOActor (Int, Int) -> Void)? = nil,
            onTitleChange: (@TerminalIOActor (String) -> Void)? = nil,
            onNotification: (@TerminalIOActor (TerminalStreamMessage.TerminalNotification) -> Void)? = nil,
            onClipboard: (@TerminalIOActor (String) -> Void)? = nil,
            onResync: (@TerminalIOActor (Result<SubscriptionResult, Error>) -> Void)? = nil
        ) async throws -> SubscriptionResult {
            let subscriptionId = UUID()
            let viewerScrollbackLineLimit = configuredScrollbackLineLimit
            let snapshotScrollbackLineLimit = resolvedSnapshotScrollbackLineLimit(
                maximum: maximumSnapshotScrollbackLineLimit
            )
            let subscription = Subscription(
                id: subscriptionId,
                paneId: paneId,
                maximumSnapshotScrollbackLineLimit: maximumSnapshotScrollbackLineLimit,
                expectedWorkspacePane: expectedWorkspacePane,
                onData: onData,
                onDimensionChange: onDimensionChange,
                onTitleChange: onTitleChange,
                onNotification: onNotification,
                onClipboard: onClipboard,
                onResync: onResync
            )

            // Resolve the live route even when a previous reader has the same
            // runtime ID: the owning session can change across tmux recovery.
            let live = try await validateStreamTarget(paneId: paneId, expected: expectedWorkspacePane)
            let dims = (try? await tmuxService.getPaneDimensions(paneId)) ?? (width: 80, height: 24)
            guard
                await ensureReader(
                    paneId: paneId, sessionName: live.sessionName, target: target,
                    initialWidth: dims.width, initialHeight: dims.height, seedTitle: nil,
                    expectedServerID: live.serverID, workspaceIdentity: expectedWorkspacePane
                ) else { throw TmuxError.invalidPane(target: target) }

            guard var context = readers[paneId], context.serverID == live.serverID else {
                throw TmuxError.invalidPane(target: target)
            }

            let isFirstSubscriber = context.subscriberIds.isEmpty

            // Register every subscriber before the first suspension point. Its
            // bootstrap gate buffers only that subscriber's data, while existing
            // live subscribers continue receiving output normally. This removes
            // both historical races:
            // - first subscriber: live bytes used to arrive before its snapshot;
            // - later subscriber: bytes between capture and registration vanished.
            context.subscriberIds.insert(subscriptionId)
            readers[paneId] = context
            subscriptions[subscriptionId] = subscription

            if isFirstSubscriber {
                do {
                    try await controlClientManager.setPaneOutputEnabled(
                        paneId: paneId,
                        sessionName: context.sessionName,
                        enabled: true,
                        expectedServerID: context.serverID
                    )
                } catch {
                    await rollbackBootstrap(subscriptionId: subscriptionId, paneId: paneId)
                    throw error
                }
            }

            // Refresh dimensions for every bootstrap. A pane may have changed
            // since discovery even when another subscriber is already live.
            if
                let dims = try? await tmuxService.getPaneDimensions(target),
                var refreshed = readers[paneId],
                refreshed.reader === context.reader {
                refreshed.width = dims.width
                refreshed.height = dims.height
                readers[paneId] = refreshed
            }

            guard
                var captureContext = readers[paneId],
                captureContext.reader === context.reader,
                captureContext.subscriberIds.contains(subscriptionId) else {
                await rollbackBootstrap(
                    subscriptionId: subscriptionId,
                    paneId: paneId
                )
                throw TmuxError.invalidPane(target: target)
            }

            // Register dimension tracking once per reader so later layout
            // changes flow into the shared context.
            if !captureContext.hasRegisteredDimensions {
                do {
                    try await controlClientManager.registerPaneDimensions(
                        paneId: paneId,
                        sessionName: captureContext.sessionName,
                        dimensions: (width: captureContext.width, height: captureContext.height),
                        expectedServerID: captureContext.serverID
                    )
                    if var refreshed = readers[paneId], refreshed.reader === context.reader {
                        refreshed.hasRegisteredDimensions = true
                        readers[paneId] = refreshed
                        captureContext = refreshed
                    }
                } catch {
                    logger.warning("Failed to register pane dimensions", metadata: [
                        "paneId": "\(paneId)",
                        "error": "\(error)",
                    ])
                }
            }

            let snapshot: Data
            do {
                snapshot = try await tmuxService.capturePaneViaControlMode(
                    paneId: paneId,
                    width: captureContext.width,
                    height: captureContext.height,
                    controlClientManager: controlClientManager,
                    sessionName: captureContext.sessionName,
                    scrollbackLineLimit: snapshotScrollbackLineLimit,
                    expectedWorkspacePane: expectedWorkspacePane,
                    expectedServerID: captureContext.serverID,
                    onSnapshotBoundary: { [weak self] in
                        guard var pending = self?.subscriptions[subscriptionId] else { return }
                        pending.bootstrap.markSnapshotBoundary()
                        self?.subscriptions[subscriptionId] = pending
                    }
                )
            } catch {
                await rollbackBootstrap(
                    subscriptionId: subscriptionId,
                    paneId: paneId
                )
                throw error
            }

            // No await after this transition: the runtime actor cannot deliver another
            // pipe event between making the subscription live and returning its
            // complete initial byte stream to the caller.
            guard
                var readySubscription = subscriptions[subscriptionId],
                readySubscription.bootstrap.hasSnapshotBoundary,
                let readyContext = readers[paneId],
                readyContext.reader === context.reader,
                readyContext.subscriberIds.contains(subscriptionId) else {
                await rollbackBootstrap(
                    subscriptionId: subscriptionId,
                    paneId: paneId
                )
                throw TmuxError.invalidPane(target: target)
            }
            let initialContent = readySubscription.bootstrap.finish(with: snapshot)
            subscriptions[subscriptionId] = readySubscription
            let width = readyContext.width
            let height = readyContext.height

            if let title = readyContext.lastPublishedTitle, let cb = onTitleChange {
                cb(title)
            }

            logger.info("Subscriber ready on pane reader", metadata: [
                "paneId": "\(paneId)",
                "target": "\(target)",
                "subscriptionId": "\(subscriptionId)",
                "totalSubscribers": "\(readyContext.subscriberIds.count)",
            ])

            return SubscriptionResult(
                subscriptionId: subscriptionId,
                initialContent: initialContent,
                width: width,
                height: height,
                scrollbackLineLimit: viewerScrollbackLineLimit
            )
        }

        /// Unsubscribe from a pane stream.
        ///
        /// If this is the last subscriber, control-mode output is disabled. The
        /// scan-only OSC reader stays attached until the pane disappears.
        ///
        /// - Parameter subscriptionId: The subscription ID returned from subscribe()
        public func unsubscribe(_ subscriptionId: UUID) async {
            localDeliveries.removeValue(forKey: subscriptionId)?.stop()
            pendingFailedLocalDeliveries.removeValue(forKey: subscriptionId)?.stop()
            await unsubscribeSubscriptionState(subscriptionId)
        }

        private func unsubscribeSubscriptionState(_ subscriptionId: UUID) async {
            localRecoveries.removeValue(forKey: subscriptionId)?.task.cancel()
            guard let subscription = subscriptions.removeValue(forKey: subscriptionId) else {
                logger.debug("Subscription not found: \(subscriptionId)")
                return
            }

            let paneId = subscription.paneId
            pendingResyncRequests.remove(subscriptionId: subscriptionId, paneId: paneId)

            guard var context = readers[paneId] else {
                logger.warning("Reader not found for pane: \(paneId)")
                return
            }

            context.subscriberIds.remove(subscriptionId)
            readers[paneId] = context

            if context.subscriberIds.isEmpty {
                try? await controlClientManager.setPaneOutputEnabled(
                    paneId: paneId,
                    sessionName: context.sessionName,
                    enabled: false,
                    expectedServerID: context.serverID
                )
                logger.info("Last subscriber gone, control output disabled", metadata: [
                    "paneId": "\(paneId)",
                ])
            } else {
                logger.info("Removed subscriber from reader", metadata: [
                    "paneId": "\(paneId)",
                    "subscriptionId": "\(subscriptionId)",
                    "remainingSubscribers": "\(context.subscriberIds.count)",
                ])
            }
        }

        package func applyFittedDimensions(_ panes: [FittedTerminalPane]) {
            for pane in panes where readers[pane.paneID]?.serverID == pane.serverID {
                updateDimensions(paneId: pane.paneID, width: pane.width, height: pane.height)
            }
        }

        /// UI/discovery snapshots can predate a background Fit. Re-read geometry
        /// on the ordered control connection instead of publishing their cache.
        package func refreshDimensions(paneId: String) async {
            guard let context = readers[paneId] else { return }
            let reader = context.reader
            let serverID = context.serverID
            do {
                _ = try await controlClientManager.sendCommand(
                    "display-message -p -t \(paneId.posixSingleQuoted) '#{pid}:#{start_time}\t#{pane_width}\t#{pane_height}'",
                    sessionName: context.sessionName, expectedServerID: serverID,
                    onResponse: { [weak self] response in
                        guard let self, self.readers[paneId]?.reader === reader else { return }
                        let fields = response.output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t")
                        guard
                            !response.isError, fields.count == 3, fields[0] == serverID,
                            let width = Int(fields[1]), width > 0, let height = Int(fields[2]), height > 0 else {
                            self.logger.debug("Could not verify live pane geometry", metadata: ["paneId": "\(paneId)"])
                            return
                        }
                        self.updateDimensions(paneId: paneId, width: width, height: height)
                    }
                )
            } catch {
                logger.debug("Could not refresh live pane geometry", metadata: ["paneId": "\(paneId)", "error": "\(error)"])
            }
        }

        /// Update dimensions for a pane (called when tmux refreshes pane info).
        ///
        /// A real size change is an authoritative snapshot boundary. Subscribers
        /// first adopt the new geometry, then one pane-wide resync replaces every
        /// mirror before buffered live bytes resume.
        public func updateDimensions(paneId: String, width: Int, height: Int) {
            guard var context = readers[paneId] else { return }
            guard
                let boundary = PaneDimensionResyncBoundary(
                    currentWidth: context.width,
                    currentHeight: context.height,
                    newWidth: width,
                    newHeight: height,
                    subscriptionIds: context.subscriberIds
                ) else { return }
            context.width = boundary.width
            context.height = boundary.height
            readers[paneId] = context
            forwardDimensionChange(
                paneId: paneId,
                width: boundary.width,
                height: boundary.height
            )
            requestResync(paneId: paneId, subscriptionIds: boundary.subscriptionIds)
        }

        /// Report a terminal title change detected by a subscriber's SwiftTerm instance.
        ///
        /// SwiftTerm parses OSC 0/2 sequences from the data stream and calls its delegate.
        /// The subscriber (e.g., TerminalContainerView) reports the title back here so it can
        /// be forwarded to other subscribers (e.g., TerminalStreamService for iOS relay).
        ///
        /// - Parameters:
        ///   - paneId: The pane ID whose title changed
        ///   - title: The new terminal title
        ///   - fromSubscription: The subscription ID reporting the change (excluded from forwarding)
        public func reportTitleChange(paneId: String, title: String, fromSubscription: UUID) {
            publishTitleChange(paneId: paneId, title: title, excludingSubscription: fromSubscription)
        }

        /// Captures current content for a pane that is already streaming.
        ///
        /// A second remote viewer reuses the existing PaneStreamManager
        /// subscription. Its private downstream bootstrap buffer is cut at
        /// `onSnapshotBoundary`, ordered against live output on the same control
        /// connection, so it receives exactly `snapshot + post-boundary bytes`.
        ///
        /// - Parameter paneId: The pane ID to capture content for
        /// - Returns: Current content, width, and height if the pane has subscribers; nil otherwise
        public func currentContent(
            for paneId: String,
            expectedWorkspacePane: WorkspacePaneIdentity? = nil,
            maximumSnapshotScrollbackLineLimit: Int? = nil,
            onSnapshotBoundary: (@TerminalIOActor @Sendable () -> Void)? = nil
        ) async -> (content: Data, width: Int, height: Int, scrollbackLineLimit: Int)? {
            guard var context = readers[paneId], !context.subscriberIds.isEmpty else { return nil }
            if let dimensions = try? await tmuxService.getPaneDimensions(context.target) {
                guard var refreshed = readers[paneId], refreshed.reader === context.reader else {
                    return nil
                }
                refreshed.width = dimensions.width
                refreshed.height = dimensions.height
                readers[paneId] = refreshed
                context = refreshed
            }
            let viewerScrollbackLineLimit = configuredScrollbackLineLimit
            let snapshotScrollbackLineLimit = resolvedSnapshotScrollbackLineLimit(
                maximum: maximumSnapshotScrollbackLineLimit
            )
            guard
                let content = try? await tmuxService.capturePaneViaControlMode(
                    paneId: paneId,
                    width: context.width,
                    height: context.height,
                    controlClientManager: controlClientManager,
                    sessionName: context.sessionName,
                    scrollbackLineLimit: snapshotScrollbackLineLimit,
                    expectedWorkspacePane: expectedWorkspacePane,
                    expectedServerID: context.serverID,
                    onSnapshotBoundary: onSnapshotBoundary
                )
            else {
                return nil
            }
            guard readers[paneId]?.reader === context.reader else { return nil }
            return (content, context.width, context.height, viewerScrollbackLineLimit)
        }

        /// A slow local renderer rebuilds only its own subscription. Other
        /// subscribers remain live while this ordered capture is in progress.
        package func requestLocalResync(subscriptionId: UUID) {
            guard
                localRecoveries[subscriptionId] == nil,
                let subscription = subscriptions[subscriptionId],
                !resyncingPaneIds.contains(subscription.paneId) else { return }
            let token = UUID()
            let task = Task<Void, Never> { [weak self] in
                await self?.recoverLocal(subscriptionId: subscriptionId, token: token)
            }
            localRecoveries[subscriptionId] = LocalRecovery(token: token, task: task)
        }

        private func recoverLocal(subscriptionId: UUID, token: UUID) async {
            defer {
                if localRecoveries[subscriptionId]?.token == token {
                    localRecoveries.removeValue(forKey: subscriptionId)
                }
            }
            guard var subscription = subscriptions[subscriptionId], let context = readers[subscription.paneId] else { return }
            subscription.bootstrap = PaneSubscriptionBootstrap()
            subscriptions[subscriptionId] = subscription
            guard
                let snapshot = await currentContent(
                    for: subscription.paneId,
                    expectedWorkspacePane: subscription.expectedWorkspacePane,
                    maximumSnapshotScrollbackLineLimit: subscription.maximumSnapshotScrollbackLineLimit,
                    onSnapshotBoundary: { [weak self] in
                        guard
                            let self, self.localRecoveries[subscriptionId]?.token == token,
                            var pending = self.subscriptions[subscriptionId] else { return }
                        pending.bootstrap.markSnapshotBoundary()
                        self.subscriptions[subscriptionId] = pending
                    }
                ) else {
                if !Task.isCancelled, localRecoveries[subscriptionId]?.token == token {
                    let callback = subscriptions[subscriptionId]?.onResync
                    let delivery = localDeliveries.removeValue(forKey: subscriptionId)
                    let failure = TmuxError.invalidPane(target: subscription.paneId)
                    // Detach our own recovery handle before teardown so we don't cancel
                    // control-mode cleanup, and queue the terminal failure synchronously
                    // so an activation or cancellation arriving during await sees it.
                    localRecoveries.removeValue(forKey: subscriptionId)
                    if let delivery {
                        delivery.reset(.failure(failure))
                        if !delivery.isActivated, !isShuttingDown {
                            pendingFailedLocalDeliveries[subscriptionId] = delivery
                        }
                    }
                    await unsubscribeSubscriptionState(subscriptionId)
                    if delivery == nil {
                        callback?(.failure(failure))
                    }
                }
                return
            }
            guard
                !Task.isCancelled, localRecoveries[subscriptionId]?.token == token,
                readers[subscription.paneId]?.reader === context.reader,
                var current = subscriptions[subscriptionId], current.bootstrap.hasSnapshotBoundary else { return }
            let content = current.bootstrap.finish(with: snapshot.content)
            subscriptions[subscriptionId] = current
            current.onResync?(.success(.init(
                subscriptionId: subscriptionId,
                initialContent: content,
                width: snapshot.width,
                height: snapshot.height,
                scrollbackLineLimit: snapshot.scrollbackLineLimit
            )))
        }

        /// Requests an authoritative snapshot for one subscription. Concurrent
        /// requests for the same pane share one capture and are notified before
        /// buffered live bytes are flushed.
        package func requestResync(subscriptionId: UUID) {
            guard
                let subscription = subscriptions[subscriptionId],
                let context = readers[subscription.paneId]
            else { return }
            // Buffering and forward suppression are pane-wide. Every existing
            // subscriber therefore crosses the same snapshot boundary, even
            // when only one downstream queue requested recovery.
            requestResync(
                paneId: subscription.paneId,
                subscriptionIds: context.subscriberIds
            )
        }

        private func requestResync(paneId: String, subscriptionIds: Set<UUID>) {
            guard !subscriptionIds.isEmpty else { return }
            pendingResyncRequests.request(paneId: paneId, subscriptionIds: subscriptionIds)
            resyncingPaneIds.insert(paneId)
            startResyncTaskIfNeeded(paneId: paneId)
        }

        private func startResyncTaskIfNeeded(paneId: String) {
            guard resyncTasks[paneId] == nil else { return }
            resyncTasks[paneId] = Task { @TerminalIOActor [weak self] in
                await self?.runResyncLoop(paneId: paneId)
            }
        }

        /// Returns DEC private mode escape sequences to enable the pane's current mouse tracking mode.
        ///
        /// `capture-pane` only records text and SGR attributes, not terminal state like mouse
        /// tracking mode. Remote viewers need these sequences fed into SwiftTerm so their
        /// terminal reflects the host's mouse mode — otherwise mouse events are treated as local
        /// selection/scroll until the application redraws and re-emits the enable sequence.
        ///
        /// - Parameter paneId: The pane ID to query
        /// - Returns: Escape sequence bytes (empty if mouse mode is off or the pane is not known)
        public func mouseModeSequences(for paneId: String) async -> Data {
            guard let context = readers[paneId] else { return Data() }
            let mode: TmuxService.PaneMouseMode
            do {
                mode = try await tmuxService.getPaneMouseMode(context.target)
            } catch {
                logger.debug("Failed to query mouse mode, defaulting to off", metadata: [
                    "paneId": "\(paneId)",
                    "error": "\(error)",
                ])
                return Data()
            }

            var sequences = ""
            switch mode {
            case .standard:
                sequences += "\u{1b}[?1000h"
            case .button:
                sequences += "\u{1b}[?1002h"
            case .any:
                sequences += "\u{1b}[?1003h"
            case .off:
                return Data()
            }
            // SGR encoding is almost always paired with mouse tracking.
            sequences += "\u{1b}[?1006h"
            return Data(sequences.utf8)
        }

        /// Disconnect all readers (called on app shutdown).
        public func disconnectAll() async {
            isShuttingDown = true
            for delivery in localDeliveries.values {
                delivery.stop()
            }
            localDeliveries.removeAll()
            for delivery in pendingFailedLocalDeliveries.values {
                delivery.stop()
            }
            pendingFailedLocalDeliveries.removeAll()
            for recovery in localRecoveries.values {
                recovery.task.cancel()
            }
            localRecoveries.removeAll()
            await readerStartGate.cancelAll()

            let paneIds = Array(readers.keys)
            for paneId in paneIds {
                await tearDownReader(paneId: paneId)
            }
            subscriptions.removeAll()
            pendingResyncRequests.removeAll()
            resyncingPaneIds.removeAll()
            resyncBootstraps.removeAll()
            for task in titleCooldownTasks.values {
                task.cancel()
            }
            titleCooldownTasks.removeAll()
            paneRefreshTask?.cancel()
            paneRefreshTask = nil
            logger.info("Disconnected all pane readers")
        }

        // MARK: - Pane Lifecycle

        /// Start readers for all panes not already known. Called once on
        /// startup after initial pane discovery.
        public func startMonitoring(panes: [PaneInfo]) async {
            for pane in panes {
                let seedTitle = stabilizedCustomPaneTitle(pane.paneTitle)
                await ensureReader(
                    paneId: pane.paneId,
                    sessionName: pane.sessionName,
                    target: pane.target,
                    initialWidth: pane.width,
                    initialHeight: pane.height,
                    seedTitle: seedTitle,
                    expectedServerID: pane.tmuxServerID,
                    workspaceIdentity: pane.workspaceIdentity
                )
            }
        }

        /// Update readers based on the current pane list.
        ///
        /// Tears down readers for dead panes, starts readers for new panes,
        /// and seeds custom tmux pane titles that the OSC reader missed
        /// (e.g. set during async startup before pipe-pane attached).
        public func updateMonitoring(panes: [PaneInfo]) async {
            let currentPaneIds = Set(panes.map(\.paneId))
            let previousSessionPaneIds = Dictionary(grouping: readers, by: { $0.value.sessionName })
                .mapValues { Set($0.map(\.key)) }
            let currentSessionPaneIds = Dictionary(grouping: panes, by: \.sessionName)
                .mapValues { Set($0.map(\.paneId)) }

            // A moved pane also changes its textual target. Only rekey the
            // session-wide control client when the old session disappeared and
            // its complete pane-ID set reappeared under one new name.
            let renamedSessions = RoomRenameMapping.detectNames(
                from: previousSessionPaneIds,
                to: currentSessionPaneIds
            )
            for (oldName, newName) in renamedSessions {
                let unchanged = panes.filter { $0.sessionName == newName }.allSatisfy { pane in
                    let previous = readers[pane.paneId]
                    // Moving the last tab into a new room also preserves the full pane set.
                    if let old = previous?.workspaceIdentity, let new = pane.workspaceIdentity, !old.isSameSession(as: new) {
                        return false
                    }
                    guard let serverID = pane.tmuxServerID else { return true }
                    return previous?.serverID == serverID
                }
                if unchanged {
                    await controlClientManager.sessionRenamed(from: oldName, to: newName)
                }
            }

            let staleIds = readers.keys.filter { !currentPaneIds.contains($0) }
            for paneId in staleIds {
                _ = await readerStartGate.run(paneId: paneId) { [weak self] in
                    await self?.tearDownReader(paneId: paneId)
                    return true
                }
            }

            var acceptedPaneIDs: Set<String> = []
            for pane in panes {
                let seedTitle = stabilizedCustomPaneTitle(pane.paneTitle)
                let ready = await ensureReader(
                    paneId: pane.paneId,
                    sessionName: pane.sessionName,
                    target: pane.target,
                    initialWidth: pane.width,
                    initialHeight: pane.height,
                    seedTitle: seedTitle,
                    expectedServerID: pane.tmuxServerID,
                    workspaceIdentity: pane.workspaceIdentity
                )
                if
                    ready, let reader = readers[pane.paneId],
                    pane.tmuxServerID == nil || reader.serverID == pane.tmuxServerID,
                    pane.workspaceIdentity == nil || reader.workspaceIdentity == pane.workspaceIdentity {
                    acceptedPaneIDs.insert(pane.paneId)
                }
            }

            // Reconcile missed events without letting a delayed UI snapshot
            // undo geometry already committed by the background runtime.
            for pane in panes where acceptedPaneIDs.contains(pane.paneId) {
                if let context = readers[pane.paneId], context.width != pane.width || context.height != pane.height {
                    await refreshDimensions(paneId: pane.paneId)
                }
            }

            // Seed/update custom titles missed by the OSC reader (e.g. titles
            // tmux already had before pipe-pane attached), keeping both local
            // observers and remote subscribers in sync.
            for pane in panes where acceptedPaneIDs.contains(pane.paneId) {
                guard let stableTitle = stabilizedCustomPaneTitle(pane.paneTitle) else { continue }
                publishTitleChange(paneId: pane.paneId, title: stableTitle, excludingSubscription: nil)
            }

            for paneId in acceptedPaneIDs {
                await checkReaderHealth(paneId: paneId)
            }
        }

        /// Start periodic pane discovery to detect new tmux sessions.
        ///
        /// Control clients only detect changes within their own session;
        /// new tmux sessions need periodic discovery.
        public func startPeriodicPaneRefresh(tmuxService: TmuxService) {
            paneRefreshTask?.cancel()
            paneRefreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(10))
                    guard !Task.isCancelled else { break }
                    let panes = await tmuxService.refreshPanes()
                    await self?.updateMonitoring(panes: panes)
                }
            }
        }

        // MARK: - Reader Lifecycle Helpers

        @discardableResult
        private func ensureReader(
            paneId: String,
            sessionName: String,
            target: String,
            initialWidth: Int,
            initialHeight: Int,
            seedTitle: String?,
            expectedServerID: String? = nil,
            workspaceIdentity: WorkspacePaneIdentity? = nil
        ) async -> Bool {
            wireCallbacksIfNeeded()
            guard !isShuttingDown else { return false }
            return await readerStartGate.run(paneId: paneId) { [weak self] in
                guard let self, !self.isShuttingDown else { return false }
                let serverID: String
                do { serverID = try await self.controlClientManager.serverIdentity(for: sessionName) }
                catch {
                    self.logger.debug("Could not resolve reader server", metadata: ["paneId": "\(paneId)", "error": "\(error)"])
                    return false
                }
                guard expectedServerID == nil || expectedServerID == serverID else { return false }
                if var current = self.readers[paneId] {
                    let replacedPane: Bool
                    if let previous = current.workspaceIdentity, let workspaceIdentity {
                        replacedPane = !previous.isSamePane(as: workspaceIdentity)
                    } else {
                        replacedPane = false
                    }
                    let replaced = current.serverID != serverID || replacedPane
                    if replaced {
                        await self.tearDownReader(paneId: paneId)
                    } else {
                        let changedSession = current.sessionName != sessionName
                        if changedSession {
                            guard
                                await self.transferOutput(paneId: paneId, from: current, to: sessionName),
                                let refreshed = self.readers[paneId], refreshed.reader === current.reader else { return false }
                            current = refreshed
                        }
                        current.target = target
                        current.sessionName = sessionName
                        current.workspaceIdentity = workspaceIdentity ?? current.workspaceIdentity
                        self.readers[paneId] = current
                        if changedSession {
                            // Cover output produced between move-window and enabling the new connection.
                            self.requestResync(paneId: paneId, subscriptionIds: current.subscriberIds)
                        }
                        return true
                    }
                }
                return await self.startReader(
                    paneId: paneId, sessionName: sessionName, target: target,
                    initialWidth: initialWidth, initialHeight: initialHeight, seedTitle: seedTitle,
                    serverID: serverID, workspaceIdentity: workspaceIdentity
                )
            }
        }

        private func transferOutput(paneId: String, from previous: ReaderContext, to session: String) async -> Bool {
            let manager = controlClientManager
            let server = previous.serverID
            do {
                // A delayed discovery may still name the old room, which can
                // continue to exist and accept control commands after the move.
                if !previous.subscriberIds.isEmpty {
                    let live = try await validateStreamTarget(paneId: paneId, expected: previous.workspaceIdentity)
                    guard live.serverID == server, live.sessionName == session else { return false }
                }
                if previous.hasRegisteredDimensions {
                    try await manager.registerPaneDimensions(
                        paneId: paneId, sessionName: session, dimensions: (previous.width, previous.height), expectedServerID: server
                    )
                }
                if !previous.subscriberIds.isEmpty {
                    try await manager.setPaneOutputEnabled(paneId: paneId, sessionName: session, enabled: true, expectedServerID: server)
                }
            } catch {
                logger.warning("Could not transfer pane output", metadata: ["paneId": "\(paneId)", "error": "\(error)"])
                return false
            }
            try? await manager.setPaneOutputEnabled(paneId: paneId, sessionName: previous.sessionName, enabled: false, expectedServerID: server)
            if previous.hasRegisteredDimensions {
                await manager.unregisterPane(paneId: paneId, sessionName: previous.sessionName, expectedServerID: server)
            }
            // Unsubscribe can run while the control client is being configured.
            if !previous.subscriberIds.isEmpty, !hasActiveStream(paneId: paneId) {
                try? await manager.setPaneOutputEnabled(paneId: paneId, sessionName: session, enabled: false, expectedServerID: server)
            }
            return true
        }

        private func startReader(
            paneId: String,
            sessionName: String,
            target: String,
            initialWidth: Int,
            initialHeight: Int,
            seedTitle: String?,
            serverID: String,
            workspaceIdentity: WorkspacePaneIdentity?
        ) async -> Bool {
            let reader = PipePaneReader(paneId: paneId, fifoDirectory: fifoDirectory)
            await reader.setDelegate(self)

            do {
                try await reader.startPipePane(
                    controlClientManager: controlClientManager,
                    sessionName: sessionName,
                    expectedServerID: serverID
                )
                guard
                    !Task.isCancelled,
                    !isShuttingDown,
                    await reader.isHealthy
                else {
                    await reader.stopPipePane(
                        controlClientManager: controlClientManager,
                        sessionName: sessionName
                    )
                    return false
                }
                readers[paneId] = ReaderContext(
                    reader: reader,
                    serverID: serverID,
                    workspaceIdentity: workspaceIdentity,
                    target: target,
                    sessionName: sessionName,
                    width: initialWidth,
                    height: initialHeight,
                    subscriberIds: [],
                    terminalTitle: seedTitle,
                    lastPublishedTitle: seedTitle,
                    hasRegisteredDimensions: false
                )
                if let seedTitle {
                    if let callback = onTitleChange {
                        Task { @MainActor in callback(paneId, target, seedTitle) }
                    }
                }
                logger.debug("Started reader", metadata: ["paneId": "\(paneId)"])
                return true
            } catch {
                logger.debug("Failed to start reader", metadata: [
                    "paneId": "\(paneId)",
                    "error": "\(error)",
                ])
                return false
            }
        }

        private func tearDownReader(paneId: String) async {
            if let task = titleCooldownTasks.removeValue(forKey: paneId) {
                task.cancel()
            }
            if let task = readerRecoveryTasks.removeValue(forKey: paneId) {
                task.cancel()
                _ = await task.value
            }
            if let task = resyncTasks.removeValue(forKey: paneId) {
                task.cancel()
                _ = await task.value
            }
            pendingResyncRequests.discard(paneId: paneId)
            resyncingPaneIds.remove(paneId)
            resyncBootstraps.removeValue(forKey: paneId)

            guard let context = readers.removeValue(forKey: paneId) else { return }

            try? await controlClientManager.setPaneOutputEnabled(
                paneId: paneId,
                sessionName: context.sessionName,
                enabled: false,
                expectedServerID: context.serverID
            )

            // Drop subscriptions belonging to this pane (caller likely already
            // unsubscribed, but this guards against shutdown ordering bugs).
            for subId in context.subscriberIds {
                localDeliveries.removeValue(forKey: subId)?.stop()
                pendingFailedLocalDeliveries.removeValue(forKey: subId)?.stop()
                localRecoveries.removeValue(forKey: subId)?.task.cancel()
                subscriptions.removeValue(forKey: subId)
            }

            await context.reader.stopPipePane(
                controlClientManager: controlClientManager,
                sessionName: context.sessionName
            )

            if context.hasRegisteredDimensions {
                await controlClientManager.unregisterPane(
                    paneId: paneId,
                    sessionName: context.sessionName,
                    expectedServerID: context.serverID
                )
            }

            logger.debug("Tore down reader", metadata: ["paneId": "\(paneId)"])
        }

        // MARK: - PipePaneReaderDelegate

        package func pipePaneReader(
            _ reader: PipePaneReader,
            paneId: String,
            didReceiveNotification notification: TerminalStreamMessage.TerminalNotification
        ) {
            guard readers[paneId]?.reader === reader else { return }
            forwardNotification(paneId: paneId, notification: notification)
        }

        package func pipePaneReader(_ reader: PipePaneReader, paneId: String, didReceiveTitle title: String) {
            guard readers[paneId]?.reader === reader else { return }
            handleStreamTitleChange(paneId: paneId, title: title)
        }

        package func pipePaneReader(_ reader: PipePaneReader, paneId: String, didReceiveClipboard content: String) {
            guard readers[paneId]?.reader === reader else { return }
            forwardClipboard(paneId: paneId, content: content)
        }

        package func pipePaneReader(_ reader: PipePaneReader, paneId: String, didReceiveProgress progress: TerminalProgressState) {
            guard readers[paneId]?.reader === reader else { return }
            if let callback = onProgress {
                Task { @MainActor in callback(paneId, progress) }
            }
        }

        package func pipePaneReader(_ reader: PipePaneReader, didDetectCodexStartupHookReviewIn paneId: String) {
            guard readers[paneId]?.reader === reader, let callback = onCodexStartupHookReview else { return }
            Task { @MainActor in await callback(paneId) }
        }

        package func pipePaneReader(
            _ reader: PipePaneReader,
            paneId: String,
            didTerminate reason: PipePaneReaderTermination
        ) {
            scheduleReaderRecovery(paneId: paneId, reader: reader, reason: reason.description)
        }

        private func checkReaderHealth(paneId: String) async {
            guard !isShuttingDown, let context = readers[paneId], readerRecoveryTasks[paneId] == nil else { return }
            do {
                // FileHandle may never signal EOF when a FIFO loses its writer.
                // Query live tmux state rather than trusting an old pane snapshot.
                let pipe = try await controlClientManager.sendCommand(
                    "display-message -p -t '\(paneId)' '#{pane_pipe}'",
                    sessionName: context.sessionName,
                    expectedServerID: context.serverID
                )
                let healthy = await context.reader.isHealthy
                if pipe.output.trimmingCharacters(in: .whitespacesAndNewlines) == "0" || !healthy {
                    scheduleReaderRecovery(paneId: paneId, reader: context.reader, reason: "periodic health check")
                }
            } catch {
                logger.debug("Could not check pane reader", metadata: [
                    "paneId": "\(paneId)", "error": "\(error)",
                ])
            }
        }

        private func scheduleReaderRecovery(paneId: String, reader: PipePaneReader, reason: String) {
            guard
                !Task.isCancelled,
                !isShuttingDown,
                readers[paneId]?.reader === reader,
                readerRecoveryTasks[paneId] == nil
            else { return }

            logger.warning("Recovering terminated pane reader", metadata: [
                "paneId": "\(paneId)",
                "reason": "\(reason)",
            ])
            readerRecoveryTasks[paneId] = Task { @TerminalIOActor [weak self] in
                await self?.recoverReader(paneId: paneId, reader: reader)
            }
        }

        // MARK: - Private Forwarding

        private func handleControlOutput(paneId: String, data: Data) {
            TerminalTransportMetrics.shared.recordLocalOutput(paneId: paneId)
            forwardData(paneId: paneId, data: data)
        }

        private func forwardData(paneId: String, data: Data) {
            if resyncingPaneIds.contains(paneId) {
                if var bootstrap = resyncBootstraps[paneId] {
                    _ = bootstrap.route(data)
                    resyncBootstraps[paneId] = bootstrap
                }
                // Pending subscriptions have their own snapshot boundaries.
                // Keep feeding their private buffers, even while live mirrors
                // are suppressed behind the pane-wide resync boundary.
                for subscriberId in readers[paneId]?.subscriberIds ?? [] {
                    guard
                        var subscription = subscriptions[subscriberId],
                        subscription.bootstrap.isCollecting else { continue }
                    _ = subscription.bootstrap.route(data)
                    subscriptions[subscriberId] = subscription
                }
                return
            }
            guard let context = readers[paneId] else { return }

            for subscriberId in context.subscriberIds {
                guard var subscription = subscriptions[subscriberId] else { continue }
                let liveData = subscription.bootstrap.route(data)
                subscriptions[subscriberId] = subscription
                if let liveData {
                    subscription.onData(liveData)
                }
            }
        }

        /// Removes a failed bootstrap without disturbing subscribers that were
        /// already live. If it was the first subscriber, disable control output.
        private func rollbackBootstrap(
            subscriptionId: UUID,
            paneId: String
        ) async {
            subscriptions.removeValue(forKey: subscriptionId)
            guard var context = readers[paneId] else { return }
            context.subscriberIds.remove(subscriptionId)
            readers[paneId] = context

            if context.subscriberIds.isEmpty {
                try? await controlClientManager.setPaneOutputEnabled(
                    paneId: paneId,
                    sessionName: context.sessionName,
                    enabled: false,
                    expectedServerID: context.serverID
                )
            }
        }

        /// Restarts the notification-only FIFO reader without disturbing the
        /// terminal stream, whose bytes use the independent control connection.
        private func recoverReader(paneId: String, reader: PipePaneReader) async {
            defer {
                readerRecoveryTasks[paneId] = nil
            }

            while !Task.isCancelled, !isShuttingDown {
                guard let context = readers[paneId], context.reader === reader else { return }

                await reader.stopPipePane(
                    controlClientManager: controlClientManager,
                    sessionName: context.sessionName
                )
                guard !Task.isCancelled, !isShuttingDown else { return }
                guard readers[paneId]?.reader === reader else { return }

                do {
                    try await reader.startPipePane(
                        controlClientManager: controlClientManager,
                        sessionName: context.sessionName,
                        expectedServerID: context.serverID
                    )
                } catch {
                    logger.warning("Failed to restart pane reader; retrying", metadata: [
                        "paneId": "\(paneId)",
                        "error": "\(error)",
                    ])
                }

                if await reader.isHealthy {
                    guard readers[paneId]?.reader === reader else { return }
                    logger.info("Recovered notification-only pane reader", metadata: [
                        "paneId": "\(paneId)",
                    ])
                    return
                }

                try? await Task.sleep(for: .milliseconds(500))
            }
        }

        private func runResyncLoop(paneId: String) async {
            defer {
                resyncTasks[paneId] = nil
                resyncingPaneIds.remove(paneId)
                resyncBootstraps.removeValue(forKey: paneId)
            }

            while !Task.isCancelled {
                guard
                    pendingResyncRequests.hasRequests(paneId: paneId),
                    let originalContext = readers[paneId]
                else { return }
                // Consume this round before suspending. A new request from the
                // same subscriber must remain visible for a following capture.
                let targets = pendingResyncRequests.take(paneId: paneId)
                for id in targets {
                    if let recovery = localRecoveries.removeValue(forKey: id) {
                        recovery.task.cancel()
                        if var subscription = subscriptions[id] {
                            subscription.bootstrap.discardForSharedResync()
                            subscriptions[id] = subscription
                        }
                    }
                }

                resyncBootstraps[paneId] = PaneSubscriptionBootstrap()
                let dimensions = try? await tmuxService.getPaneDimensions(originalContext.target)
                // The runtime actor is reentrant across the query. Never write back the
                // pre-await context: subscribers may have joined/left, or the
                // title/session metadata may have changed while it was pending.
                // Revalidate even on query failure and do not revive a reader
                // whose resync was cancelled by teardown.
                guard
                    !Task.isCancelled, !isShuttingDown,
                    var context = readers[paneId],
                    context.reader === originalContext.reader else { return }
                if let dimensions {
                    context.width = dimensions.width
                    context.height = dimensions.height
                    readers[paneId] = context
                }

                let viewerScrollbackLineLimit = configuredScrollbackLineLimit
                let snapshotScrollbackLineLimit = context.subscriberIds
                    .compactMap { subscriptions[$0] }
                    .map {
                        resolvedSnapshotScrollbackLineLimit(
                            maximum: $0.maximumSnapshotScrollbackLineLimit
                        )
                    }
                    .max() ?? viewerScrollbackLineLimit
                let captured: Data
                do {
                    captured = try await tmuxService.capturePaneViaControlMode(
                        paneId: paneId,
                        width: context.width,
                        height: context.height,
                        controlClientManager: controlClientManager,
                        sessionName: context.sessionName,
                        scrollbackLineLimit: snapshotScrollbackLineLimit,
                        expectedWorkspacePane: context.subscriberIds.compactMap { subscriptions[$0]?.expectedWorkspacePane }.first,
                        expectedServerID: context.serverID,
                        onSnapshotBoundary: { [weak self] in
                            guard var bootstrap = self?.resyncBootstraps[paneId] else { return }
                            bootstrap.markSnapshotBoundary()
                            self?.resyncBootstraps[paneId] = bootstrap
                        }
                    )
                } catch {
                    if Task.isCancelled {
                        return
                    }
                    let failureTargets = targets
                        .union(readers[paneId]?.subscriberIds ?? [])
                        .union(pendingResyncRequests.take(paneId: paneId))
                    for subscriptionId in failureTargets {
                        guard
                            let subscription = subscriptions[subscriptionId],
                            !subscription.bootstrap.isCollecting else { continue }
                        subscription.onResync?(.failure(error))
                    }
                    logger.error("Failed to resynchronize pane stream", metadata: [
                        "paneId": "\(paneId)",
                        "error": "\(error)",
                    ])
                    return
                }

                guard
                    !Task.isCancelled, !isShuttingDown,
                    readers[paneId]?.reader === context.reader else { return }
                guard var bootstrap = resyncBootstraps[paneId], bootstrap.hasSnapshotBoundary else {
                    logger.error("Missing ordered snapshot boundary", metadata: [
                        "paneId": "\(paneId)",
                    ])
                    return
                }

                TerminalTransportMetrics.shared.recordResync()
                // Output was suppressed pane-wide, including for subscribers
                // that finished joining during capture. All currently live
                // subscribers must receive this snapshot before the tail.
                let currentSubscriberIds = readers[paneId]?.subscriberIds ?? []
                for subscriptionId in currentSubscriberIds {
                    guard
                        let subscription = subscriptions[subscriptionId],
                        !subscription.bootstrap.isCollecting else { continue }
                    subscription.onResync?(.success(SubscriptionResult(
                        subscriptionId: subscriptionId,
                        initialContent: captured,
                        width: context.width,
                        height: context.height,
                        scrollbackLineLimit: viewerScrollbackLineLimit
                    )))
                }

                // Reset callbacks install downstream barriers synchronously on the runtime actor. Only bytes
                // emitted after the visible capture's `%end` are replayed.
                let postSnapshotData = bootstrap.finish(with: Data())
                resyncBootstraps.removeValue(forKey: paneId)
                resyncingPaneIds.remove(paneId)
                if !postSnapshotData.isEmpty {
                    for subscriptionId in currentSubscriberIds {
                        guard
                            let subscription = subscriptions[subscriptionId],
                            !subscription.bootstrap.isCollecting else { continue }
                        // Collecting subscriptions already buffered these bytes
                        // against their private boundary; never append twice.
                        subscription.onData(postSnapshotData)
                    }
                }

                guard pendingResyncRequests.hasRequests(paneId: paneId) else { return }
                resyncingPaneIds.insert(paneId)
            }
        }

        private func forwardDimensionChange(paneId: String, width: Int, height: Int) {
            guard let context = readers[paneId] else { return }

            for subscriberId in context.subscriberIds {
                if
                    let subscription = subscriptions[subscriberId],
                    !subscription.bootstrap.isCollecting,
                    let callback = subscription.onDimensionChange {
                    callback(width, height)
                }
            }
        }

        private func forwardTitleChange(paneId: String, title: String, excludingSubscription: UUID?) {
            guard let context = readers[paneId] else { return }

            for subscriberId in context.subscriberIds where subscriberId != excludingSubscription {
                if
                    let subscription = subscriptions[subscriberId],
                    let callback = subscription.onTitleChange {
                    callback(title)
                }
            }
        }

        /// Handle title change detected by the per-pane reader (from raw pipe-pane data).
        /// Updates the reader context and forwards to all subscribers and the global handler.
        private func handleStreamTitleChange(paneId: String, title: String) {
            publishTitleChange(paneId: paneId, title: title, excludingSubscription: nil)
        }

        private func publishTitleChange(paneId: String, title: String, excludingSubscription: UUID?) {
            let stableTitle = TerminalTitleStabilizer.stabilize(title)
            guard var context = readers[paneId] else { return }
            guard !stableTitle.isEmpty, context.terminalTitle != stableTitle else { return }
            context.terminalTitle = stableTitle

            guard titleCooldownTasks[paneId] == nil else {
                if context.hasPendingTitle, context.pendingTitleExcluding != excludingSubscription {
                    context.pendingTitleExcluding = nil
                } else if !context.hasPendingTitle {
                    context.pendingTitleExcluding = excludingSubscription
                }
                context.hasPendingTitle = true
                readers[paneId] = context
                return
            }

            context.lastPublishedTitle = stableTitle
            context.hasPendingTitle = false
            context.pendingTitleExcluding = nil
            readers[paneId] = context
            emitTitleChange(
                paneId: paneId,
                target: context.target,
                title: stableTitle,
                excludingSubscription: excludingSubscription
            )
            scheduleTitleCooldown(paneId: paneId, reader: context.reader)
        }

        private func emitTitleChange(
            paneId: String,
            target: String,
            title: String,
            excludingSubscription: UUID?
        ) {
            if let callback = onTitleChange {
                Task { @MainActor in callback(paneId, target, title) }
            }
            forwardTitleChange(paneId: paneId, title: title, excludingSubscription: excludingSubscription)
        }

        private func scheduleTitleCooldown(paneId: String, reader: PipePaneReader) {
            guard titlePublishInterval > .zero else { return }
            let interval = titlePublishInterval
            let clock = titleClock
            titleCooldownTasks[paneId] = Task { @TerminalIOActor [weak self] in
                do {
                    try await clock.sleep(for: interval)
                } catch {
                    return
                }
                self?.finishTitleCooldown(paneId: paneId, reader: reader)
            }
        }

        private func finishTitleCooldown(paneId: String, reader: PipePaneReader) {
            titleCooldownTasks.removeValue(forKey: paneId)
            guard !Task.isCancelled, var context = readers[paneId], context.reader === reader else { return }
            guard context.hasPendingTitle, let latestTitle = context.terminalTitle else { return }
            let excluding = context.pendingTitleExcluding
            context.hasPendingTitle = false
            context.pendingTitleExcluding = nil
            guard latestTitle != context.lastPublishedTitle else {
                readers[paneId] = context
                return
            }
            context.lastPublishedTitle = latestTitle
            readers[paneId] = context
            emitTitleChange(
                paneId: paneId,
                target: context.target,
                title: latestTitle,
                excludingSubscription: excluding
            )
            scheduleTitleCooldown(paneId: paneId, reader: reader)
        }

        private func forwardClipboard(paneId: String, content: String) {
            guard let context = readers[paneId] else { return }
            for subscriberId in context.subscriberIds {
                if
                    let subscription = subscriptions[subscriberId],
                    let callback = subscription.onClipboard {
                    callback(content)
                }
            }
        }

        private func forwardNotification(
            paneId: String,
            notification: TerminalStreamMessage.TerminalNotification
        ) {
            // Call global handler unconditionally — desktop notifications fire
            // even for panes that aren't being mirrored.
            if let callback = onNotification {
                Task { @MainActor in callback(paneId, notification) }
            }

            // Forward to per-subscriber handlers (only if a stream has subscribers)
            guard let context = readers[paneId] else { return }
            for subscriberId in context.subscriberIds {
                if
                    let subscription = subscriptions[subscriberId],
                    let callback = subscription.onNotification {
                    callback(notification)
                }
            }
        }
    }

#endif

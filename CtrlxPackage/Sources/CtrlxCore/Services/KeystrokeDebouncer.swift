import CtrlxNetworking
import Dependencies
import Foundation
import OSLog

private let questionInputLogger = Logger(subsystem: "com.jicezeng.ctrlx", category: "CodexQuestions")

/// Accumulates rapid keystrokes and flushes them within a bounded time window.
///
/// Shared between iOS and macOS viewer terminal views. The window starts with the
/// first key and never slides, so continuous typing cannot postpone transmission
/// indefinitely. Keys do not wait for a round-trip response; clipboard pastes
/// and question intents acknowledge completion before subsequent input drains.
///
/// ## Ordering guarantee
///
/// A single `sendTask` drains a FIFO queue of send operations. Each flush or
/// raw-input call appends to the queue and signals the task. Because only one
/// task reads from the queue, WebSocket writes are strictly ordered even when
/// multiple flush timers fire close together (Swift does not guarantee FIFO
/// scheduling of `@MainActor` continuations).
@MainActor
final public class KeystrokeDebouncer {
    /// Maximum time the oldest buffered key may wait before entering the send queue.
    /// The FIFO send loop, rather than a long sliding debounce, is responsible for
    /// preserving order across batches.
    package static let defaultDebounceInterval: Duration = .milliseconds(10)

    private let paneId: String
    private let debounceInterval: Duration
    private let sendOp: @MainActor (SendOp) async -> Bool

    @Dependency(\.continuousClock) private var clock

    private var keyBuffer: [TmuxKey] = []
    private var flushTask: Task<Void, Never>?

    /// FIFO queue of operations for the send task.
    private struct PendingSend {
        package let operation: SendOp
        package let momentumGeneration: UInt64?
        package let onResult: (@MainActor (Bool) -> Void)?

        package var isMomentumScroll: Bool {
            momentumGeneration != nil
        }
    }

    private var sendQueue: [PendingSend] = []
    private var sendTask: Task<Void, Never>?
    private var sendContinuation: CheckedContinuation<Void, Never>?
    private var inFlightResult: (@MainActor (Bool) -> Void)?
    private var momentumGeneration: UInt64 = 0

    /// Re-checked at dequeue time before each inertial wheel packet is sent so
    /// backgrounding, focus loss, or mode exit cannot drain stale momentum.
    public var shouldSendMomentumScroll: @MainActor () -> Bool = { true }

    /// Operation queued for sending. Internal so tests can match against the
    /// values pulled out of the queue.
    package enum SendOp: Equatable {
        case keys([TmuxKey])
        case pasteText(String)
        case pasteNote(RoomNoteContent)
        case rawInput(Data)
        case expandCodexQuestions(Int, questionID: String? = nil)
    }

    public convenience init(
        paneId: String,
        relayClient: ViewerRelayClient,
        onPasteFailure: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        let binding = relayClient.workspaceInputState.binding(paneID: paneId)
        self.init(paneId: paneId) { op in
            let result: Result<CommandResponseMessage, Error>
            switch op {
            case let .pasteNote(content):
                do {
                    try await relayClient.pasteRoomNote(content, paneID: paneId, binding: binding)
                    return true
                } catch {
                    if !Task.isCancelled {
                        onPasteFailure(error.localizedDescription)
                    }
                    return false
                }
            case let .keys(keys):
                result = await relayClient.sendCommand(SendKeystroke(keys), paneId: paneId, inputBinding: binding)
            case let .pasteText(text):
                result = await relayClient.sendCommand(PasteTerminalText(text: text), paneId: paneId, inputBinding: binding)
            case let .rawInput(data):
                result = await relayClient.sendCommand(SendRawInput(data: data), paneId: paneId, inputBinding: binding)
            case let .expandCodexQuestions(count, questionID):
                result = await relayClient.sendCommand(ExpandCodexQuestions(expectedCount: count, expectedQuestionID: questionID), paneId: paneId, timeout: 2, inputBinding: binding)
            }
            if case let .failure(error) = result {
                if case .pasteText = op, !Task.isCancelled {
                    onPasteFailure(error.localizedDescription)
                }
                if case .expandCodexQuestions = op, !Task.isCancelled {
                    questionInputLogger.notice("Question acknowledgement failed: pane=\(paneId, privacy: .public) reason=transport-or-capability")
                }
                return false
            }
            if case .expandCodexQuestions = op, case let .success(response) = result {
                if response.codexQuestionsHandled == nil {
                    questionInputLogger.notice("Question acknowledgement missing: pane=\(paneId, privacy: .public)")
                }
                return response.success && response.codexQuestionsHandled == true
            }
            return true
        }
    }

    /// Internal initialiser used by tests to capture send operations without
    /// standing up a full `ViewerRelayClient`. The debounce interval is also
    /// exposed here so tests can pin it to a known value driven by `TestClock`.
    package init(
        paneId: String,
        debounceInterval: Duration = KeystrokeDebouncer.defaultDebounceInterval,
        sendOp: @escaping @MainActor (SendOp) async -> Bool
    ) {
        self.paneId = paneId
        self.debounceInterval = debounceInterval
        self.sendOp = sendOp
        startSendLoop()
    }

    /// Add keys to the current bounded batch.
    ///
    /// Only the first key schedules the flush. Later keys join that batch without
    /// moving its deadline, which keeps latency bounded during continuous typing.
    public func enqueue(_ keys: [TmuxKey]) {
        guard !keys.isEmpty else { return }
        cancelPendingMomentumScroll()
        keyBuffer.append(contentsOf: keys)

        guard flushTask == nil else { return }

        let interval = debounceInterval
        flushTask = Task(priority: .userInitiated) { [weak self] in
            do {
                try await self?.clock.sleep(for: interval)
            } catch {
                return
            }
            self?.flushTask = nil
            self?.flushBuffer()
        }
    }

    /// Sends a complete key batch without the time-based batching window.
    ///
    /// macOS first coalesces SwiftTerm's synchronous Meta/Option callbacks on
    /// the current runloop turn, so waiting another 10 ms here adds latency but
    /// cannot improve the batch. Pending timed keys are flushed ahead of this
    /// batch to preserve FIFO ordering.
    public func enqueueImmediately(_ keys: [TmuxKey]) {
        guard !keys.isEmpty else { return }
        cancelPendingMomentumScroll()
        flushTask?.cancel()
        flushTask = nil
        flushBuffer()
        enqueueSendOp(.keys(keys))
    }

    /// Immediately flush any buffered keystrokes, then send raw bytes
    /// (e.g., mouse escape sequences).
    ///
    /// Raw input is not debounced — it's already batched by the scroll event
    /// overlay — but it goes through the send queue to preserve ordering with
    /// keystrokes.
    public func enqueueRawInput(_ data: Data) {
        flushTask?.cancel()
        flushTask = nil
        flushBuffer()
        enqueueSendOp(.rawInput(data))
    }

    /// Sends an inertial mouse-scroll tick with a strict backlog cap so remote
    /// TUIs stop promptly when the user touches down, switches panes, or types.
    /// Never reorders or drops non-momentum keyboard/paste operations.
    public func enqueueMomentumScrollInput(_ data: Data, maxQueued: Int = 3) {
        guard !data.isEmpty, maxQueued > 0, shouldSendMomentumScroll() else { return }
        flushTask?.cancel()
        flushTask = nil
        flushBuffer()
        var queuedMomentum = sendQueue.count { $0.isMomentumScroll }
        while
            queuedMomentum >= maxQueued,
            let oldestIndex = sendQueue.firstIndex(where: \.isMomentumScroll) {
            sendQueue.remove(at: oldestIndex)
            queuedMomentum -= 1
        }
        enqueueSendOp(.rawInput(data), momentumGeneration: momentumGeneration)
    }

    /// Drops unsent inertial scroll events without touching buffered or queued
    /// keyboard, paste, note, or question operations.
    public func cancelPendingMomentumScroll() {
        momentumGeneration &+= 1
        sendQueue.removeAll(where: \.isMomentumScroll)
    }

    /// A paste follows already typed keys and precedes subsequent typing/Send.
    /// Keep the payload intact, including all hard line breaks.
    public func enqueuePasteText(_ text: String) {
        guard !text.isEmpty else { return }
        cancelPendingMomentumScroll()
        flushTask?.cancel()
        flushTask = nil
        flushBuffer()
        enqueueSendOp(.pasteText(text))
    }

    public func enqueueRoomNote(_ content: RoomNoteContent) {
        guard !content.isEmpty else { return }
        cancelPendingMomentumScroll()
        flushTask?.cancel()
        flushTask = nil
        flushBuffer()
        enqueueSendOp(.pasteNote(content))
    }

    /// The guarded opener must follow already typed keys, not race them via a
    /// second relay send task. Report the Host result, including cancellation.
    public func enqueueCodexQuestionExpansion(expectedCount: Int, expectedQuestionID: String? = nil, onResult: @escaping @MainActor (Bool) -> Void = { _ in }) {
        cancelPendingMomentumScroll()
        flushTask?.cancel()
        flushTask = nil
        flushBuffer()
        enqueueSendOp(.expandCodexQuestions(expectedCount, questionID: expectedQuestionID), onResult: onResult)
    }

    /// Cancel any pending debounce and in-flight sends.
    public func cancelAll() {
        let results = [inFlightResult].compactMap { $0 } + sendQueue.compactMap(\.onResult)
        inFlightResult = nil
        flushTask?.cancel()
        flushTask = nil
        keyBuffer.removeAll()
        sendQueue.removeAll()
        sendTask?.cancel()
        sendTask = nil
        if let cont = sendContinuation {
            sendContinuation = nil
            cont.resume()
        }
        for result in results {
            result(false)
        }
    }

    // MARK: - Private

    /// Move buffered keys into the send queue.
    private func flushBuffer() {
        guard !keyBuffer.isEmpty else { return }
        let keys = keyBuffer
        keyBuffer.removeAll()
        enqueueSendOp(.keys(keys))
    }

    /// Append an operation and wake the send loop.
    private func enqueueSendOp(
        _ op: SendOp,
        momentumGeneration: UInt64? = nil,
        onResult: (@MainActor (Bool) -> Void)? = nil
    ) {
        sendQueue.append(PendingSend(operation: op, momentumGeneration: momentumGeneration, onResult: onResult))
        if sendTask == nil {
            startSendLoop()
            return
        }
        if let cont = sendContinuation {
            sendContinuation = nil
            cont.resume()
        }
    }

    /// Long-running task that drains the send queue in FIFO order.
    private func startSendLoop() {
        guard sendTask == nil else { return }
        sendTask = Task(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }

                if self.sendQueue.isEmpty {
                    // Park until enqueueSendOp wakes us.
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        self.sendContinuation = cont
                    }
                    continue
                }

                let pending = self.sendQueue.removeFirst()
                if let generation = pending.momentumGeneration {
                    guard generation == self.momentumGeneration, self.shouldSendMomentumScroll() else {
                        continue
                    }
                }
                self.inFlightResult = pending.onResult
                let succeeded = await self.sendOp(pending.operation)
                guard !Task.isCancelled else { return }
                let onResult = self.inFlightResult
                self.inFlightResult = nil
                onResult?(succeeded)
            }
        }
    }
}

#if os(macOS)
    import AppKit
    import CoreGraphics
    import Dependencies
    import DependenciesMacros
    import Foundation
    import os.lock

    /// Queries whether a user is actively present at this Mac's console (unlocked,
    /// display awake, and recent keyboard/mouse input) before suppressing completion
    /// notifications as "actively viewed".
    @DependencyClient
    public struct LocalUserPresenceClient: Sendable {
        /// Idle duration (seconds without keyboard/mouse input) after which the Mac
        /// no longer auto-acknowledges completions as actively viewed.
        public static let defaultIdleThreshold: TimeInterval = 180

        /// Whether the login session is locked or switched away from the active console.
        public var isScreenLockedOrOffConsole: @Sendable () -> Bool = { false }

        /// Whether the target display (or all online displays when `nil`) is asleep.
        public var isDisplayAsleep: @Sendable (_ screenNumber: CGDirectDisplayID?) -> Bool = { _ in false }

        /// Seconds elapsed since the last HID input event, or `nil` if unavailable.
        public var idleSeconds: @Sendable () -> TimeInterval? = { 0 }

        /// Emits when console presence or in-app user interaction recovers while an
        /// already-focused window is waiting to re-evaluate an unread completion.
        public var presenceRecoveryEvents: @Sendable () -> AsyncStream<Void> = {
            AsyncStream { $0.finish() }
        }

        /// Returns `true` only when the user is unlocked on the console, the display is
        /// awake, and HID input occurred more recently than `idleThreshold`.
        public func isUserPresent(
            screenNumber: CGDirectDisplayID? = nil,
            idleThreshold: TimeInterval = Self.defaultIdleThreshold
        ) -> Bool {
            guard !isScreenLockedOrOffConsole() else { return false }
            guard !isDisplayAsleep(screenNumber) else { return false }
            if let idle = idleSeconds(), idle.isFinite, idle >= idleThreshold {
                return false
            }
            return true
        }
    }

    extension LocalUserPresenceClient: DependencyKey {
        public static let testValue = Self(
            isScreenLockedOrOffConsole: { false },
            isDisplayAsleep: { _ in false },
            idleSeconds: { 0 },
            presenceRecoveryEvents: { AsyncStream { $0.finish() } }
        )
        public static let previewValue = Self(
            isScreenLockedOrOffConsole: { false },
            isDisplayAsleep: { _ in false },
            idleSeconds: { 0 },
            presenceRecoveryEvents: { AsyncStream { $0.finish() } }
        )

        public static let liveValue = Self(
            isScreenLockedOrOffConsole: { LocalUserPresenceMonitor.shared.isScreenLockedOrOffConsole() },
            isDisplayAsleep: { LocalUserPresenceMonitor.shared.isDisplayAsleep(screenNumber: $0) },
            idleSeconds: { LocalUserPresenceMonitor.liveIdleSeconds() },
            presenceRecoveryEvents: { LocalUserPresenceMonitor.shared.presenceRecoveryEvents() }
        )
    }

    /// Process-lifetime observer for macOS lock, fast-user-switch, and display-sleep
    /// transitions, paired with live CoreGraphics queries so initial state is accurate
    /// even if CtrlX started while locked or asleep.
    private final class LocalUserPresenceMonitor: @unchecked Sendable {
        package static let shared = LocalUserPresenceMonitor()

        private struct State {
            package var screenLocked = false
            package var sessionInactive = false
            package var displaysAsleep = false
            package var observersInstalled = false
            package var recoveryWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
            package var lastActivityNotification: ContinuousClock.Instant?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        @MainActor private var localActivityMonitor: Any?

        private init() {
            installObserversIfNeeded()
        }

        private func installObserversIfNeeded() {
            let shouldInstall = state.withLock { current -> Bool in
                guard !current.observersInstalled else { return false }
                current.observersInstalled = true
                return true
            }
            guard shouldInstall else { return }

            let distributed = DistributedNotificationCenter.default()
            distributed.addObserver(
                forName: Notification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.state.withLock { $0.screenLocked = true }
            }
            distributed.addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.state.withLock {
                    $0.screenLocked = false
                    $0.sessionInactive = false
                    $0.displaysAsleep = false
                }
                self?.notifyRecoveryWaiters(throttle: false)
            }

            let workspace = NSWorkspace.shared.notificationCenter
            workspace.addObserver(
                forName: NSWorkspace.screensDidSleepNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.state.withLock { $0.displaysAsleep = true }
            }
            workspace.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.state.withLock { $0.displaysAsleep = false }
                self?.notifyRecoveryWaiters(throttle: false)
            }
            workspace.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.state.withLock { $0.displaysAsleep = true }
            }
            workspace.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.state.withLock { $0.displaysAsleep = false }
                self?.notifyRecoveryWaiters(throttle: false)
            }
            workspace.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.state.withLock { $0.sessionInactive = true }
            }
            workspace.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.state.withLock {
                    $0.sessionInactive = false
                    $0.screenLocked = false
                }
                self?.notifyRecoveryWaiters(throttle: false)
            }
        }

        package func presenceRecoveryEvents() -> AsyncStream<Void> {
            let id = UUID()
            return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
                state.withLock { $0.recoveryWaiters[id] = continuation }
                continuation.onTermination = { [weak self] _ in
                    self?.removeRecoveryWaiter(id)
                }
                Task { @MainActor [weak self] in
                    self?.syncLocalActivityMonitor()
                }
            }
        }

        private func removeRecoveryWaiter(_ id: UUID) {
            state.withLock { _ = $0.recoveryWaiters.removeValue(forKey: id) }
            Task { @MainActor [weak self] in
                self?.syncLocalActivityMonitor()
            }
        }

        private func notifyRecoveryWaiters(throttle: Bool) {
            let now = ContinuousClock.now
            let continuations: [AsyncStream<Void>.Continuation] = state.withLock { current in
                guard !current.recoveryWaiters.isEmpty else { return [] }
                if throttle, let last = current.lastActivityNotification, now - last < .milliseconds(200) {
                    return []
                }
                current.lastActivityNotification = now
                return Array(current.recoveryWaiters.values)
            }
            for continuation in continuations {
                continuation.yield(())
            }
        }

        /// Installs a local in-process NSEvent monitor only while at least one focused
        /// surface is waiting for the user to return from idle, and tears it down as
        /// soon as no waiter remains.
        @MainActor
        private func syncLocalActivityMonitor() {
            let hasWaiters = state.withLock { !$0.recoveryWaiters.isEmpty }
            if hasWaiters, localActivityMonitor == nil {
                let mask: NSEvent.EventTypeMask = [
                    .mouseMoved,
                    .leftMouseDown,
                    .rightMouseDown,
                    .otherMouseDown,
                    .scrollWheel,
                    .keyDown,
                ]
                localActivityMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                    self?.notifyRecoveryWaiters(throttle: true)
                    return event
                }
            } else if !hasWaiters, let monitor = localActivityMonitor {
                NSEvent.removeMonitor(monitor)
                localActivityMonitor = nil
            }
        }

        package func isScreenLockedOrOffConsole() -> Bool {
            let observedUnavailable = state.withLock { $0.screenLocked || $0.sessionInactive }
            if observedUnavailable {
                return true
            }
            return Self.cgSessionLockedOrOffConsole()
        }

        package func isDisplayAsleep(screenNumber: CGDirectDisplayID?) -> Bool {
            if state.withLock({ $0.displaysAsleep }) {
                return true
            }
            if let screenNumber {
                return CGDisplayIsAsleep(screenNumber) != 0
            }
            var displayCount: UInt32 = 0
            var displays = [CGDirectDisplayID](repeating: 0, count: 16)
            if CGGetOnlineDisplayList(UInt32(displays.count), &displays, &displayCount) == .success, displayCount > 0 {
                return displays.prefix(Int(displayCount)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
            }
            return CGDisplayIsAsleep(CGMainDisplayID()) != 0
        }

        package static func liveIdleSeconds() -> TimeInterval? {
            // `kCGAnyInputEventType` is defined in CGEventTypes.h as `((CGEventType)(~0))`.
            guard let anyInputEventType = CGEventType(rawValue: ~0) else { return nil }
            let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEventType)
            return seconds.isFinite && seconds >= 0 ? seconds : nil
        }

        private static func cgSessionLockedOrOffConsole() -> Bool {
            guard let sessionInfo = CGSessionCopyCurrentDictionary() as? [String: Any] else {
                return true
            }
            if let locked = sessionInfo["CGSSessionScreenIsLocked"] as? Bool, locked {
                return true
            }
            if let lockedNum = sessionInfo["CGSSessionScreenIsLocked"] as? NSNumber, lockedNum.boolValue {
                return true
            }
            if let onConsole = sessionInfo["kCGSSessionOnConsoleKey"] as? Bool, !onConsole {
                return true
            }
            if let onConsoleNum = sessionInfo["kCGSSessionOnConsoleKey"] as? NSNumber, !onConsoleNum.boolValue {
                return true
            }
            return false
        }
    }
#endif

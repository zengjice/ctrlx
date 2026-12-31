#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import AppKit
    import CtrlxBrowserBridge
    import Dependencies
    import Foundation
    import os

    // swiftformat:options --self-required notice

    /// NSApplicationDelegate that runs async cleanup before the app terminates.
    ///
    /// AppKit calls `applicationShouldTerminate(_:)` for both interactive Quit
    /// and AppleScript "quit". Ordinary AppKit quit uses `.terminateLater`;
    /// Chromium routes quit here before AppKit enters its modal loop so the
    /// native message loop can unwind during async cleanup.
    ///
    /// Without this, tmux is left with `cat > FIFO` subprocesses whose reader
    /// (us) has just disappeared. The source pane then stalls until `cat`
    /// notices the broken pipe on its next write — which can be a long time
    /// for an idle pane. Wiring this hook lets us send `pipe-pane -t` to tmux
    /// before exit, which terminates the `cat` subprocesses immediately.
    @MainActor
    final public class AppShutdownDelegate: NSObject, NSApplicationDelegate, @preconcurrency CXBrowserTerminationDelegate {
        public var onOpenFiles: (@MainActor ([URL]) -> Void)?

        /// Invoked once when AppKit finishes launching the application.
        public var onDidFinishLaunching: (@MainActor () -> Void)?

        public func applicationDidFinishLaunching(_: Notification) {
            onDidFinishLaunching?()
        }

        public func application(_: NSApplication, open urls: [URL]) {
            onOpenFiles?(urls)
        }

        /// Async cleanup to run before the app terminates. Set this once at
        /// startup; if `nil` at quit time, AppKit terminates immediately.
        public var onShouldTerminate: (@MainActor () async -> Void)?

        /// Optional synchronous gate checked ONLY for installer-initiated quit
        /// requests (`cxdl` deadline AppleEvent). Returning a non-nil reason
        /// rejects the installer quit while keeping builds/artifacts intact;
        /// returning `nil` may atomically close build-queue admission before
        /// async shutdown starts.
        public var installerQuitBusyReason: (@MainActor () -> String?)?

        /// Optional synchronous hook invoked once a non-installer quit is
        /// accepted so services immediately stop accepting new work before
        /// async cleanup stages run.
        public var onAcceptShutdown: (@MainActor () -> Void)?

        /// Maximum time to wait for cleanup before forcing termination.
        public let shutdownTimeout: Duration

        private var didReply = false
        private var isCleaningUp = false
        private var usesModalReply = true
        private let logger = os.Logger(subsystem: "com.jicezeng.ctrlx", category: "shutdown")

        @Dependency(\.continuousClock) private var clock
        @Dependency(InstallerQuitRequestClient.self) private var installerQuitRequest

        /// Hook invoked when the delegate decides termination should proceed.
        /// Defaults to `NSApp.reply(toApplicationShouldTerminate: true)`.
        /// Tests substitute this to observe replies without driving AppKit.
        package var replyHandler: @MainActor () -> Void = {
            NSApp.reply(toApplicationShouldTerminate: true)
        }

        package var terminateHandler: @MainActor () -> Void = {
            NSApp.terminate(nil)
        }

        /// `@NSApplicationDelegateAdaptor` instantiates via Objective-C `init()`,
        /// which doesn't see Swift default arguments — so we need an explicit
        /// zero-arg initializer.
        public override init() {
            self.shutdownTimeout = .seconds(30)
            super.init()
        }

        public init(shutdownTimeout: Duration) {
            self.shutdownTimeout = shutdownTimeout
            super.init()
        }

        public func installNativeTerminationHandling() {
            CXBrowserSetTerminationDelegate(self)
        }

        public func tryToTerminateWithoutModalLoop() -> Bool {
            logger.notice("Quit requested via native event loop; cleanupStarted=\(self.isCleaningUp), replied=\(self.didReply)")
            if rejectInstallerQuit(hasCleanup: onShouldTerminate != nil) {
                return true
            }
            guard !didReply, let cleanup = onShouldTerminate else { return false }
            if !isCleaningUp {
                usesModalReply = false
                beginCleanup(cleanup)
            }
            return true
        }

        public func applicationShouldTerminate(
            _: NSApplication
        ) -> NSApplication.TerminateReply {
            logger.notice("Quit requested via AppKit; cleanupStarted=\(self.isCleaningUp), replied=\(self.didReply)")
            if rejectInstallerQuit(hasCleanup: onShouldTerminate != nil) {
                return .terminateCancel
            }
            guard !didReply else { return .terminateNow }
            guard let cleanup = onShouldTerminate else { return .terminateNow }
            if !isCleaningUp {
                usesModalReply = true
                beginCleanup(cleanup)
            }
            return .terminateLater
        }

        private func rejectInstallerQuit(hasCleanup: Bool) -> Bool {
            // An accepted request owns cleanup even if its sender later times out.
            guard !isCleaningUp, !didReply else { return false }
            if let reason = installerQuitRequest.rejectionReason() {
                logger.notice("Rejected Quit request: \(reason, privacy: .public)")
                return true
            }
            if installerQuitRequest.isInstallerQuitRequest() {
                if let busyReason = installerQuitBusyReason?() {
                    logger.notice("Rejected installer Quit request while busy: \(busyReason, privacy: .public)")
                    return true
                }
                return false
            }
            if hasCleanup {
                onAcceptShutdown?()
            }
            return false
        }

        private func beginCleanup(_ cleanup: @escaping @MainActor () async -> Void) {
            isCleaningUp = true
            let started = ContinuousClock.now
            logger.notice("Shutdown cleanup started; deadline=\(String(describing: self.shutdownTimeout), privacy: .public)")
            // Race the cleanup against a hard deadline. Whichever finishes
            // first calls `replyOnce()`; the second call is a no-op. This
            // guarantees the app eventually terminates even if a tmux IPC
            // hangs longer than the per-command timeout allows for.
            let timeout = shutdownTimeout
            Task { @MainActor [weak self] in
                await cleanup()
                guard let self else { return }
                self.logger.notice("Shutdown cleanup completed; elapsed=\(String(describing: started.duration(to: .now)), privacy: .public)")
                self.replyOnce(reason: "cleanup completed")
            }
            Task { @MainActor [weak self] in
                try? await self?.clock.sleep(for: timeout)
                guard let self else { return }
                if !self.didReply {
                    self.logger.warning("Shutdown cleanup exceeded \(String(describing: timeout), privacy: .public); terminating anyway")
                }
                self.replyOnce(reason: "cleanup deadline")
            }
        }

        private func replyOnce(reason: String) {
            guard !didReply else { return }
            didReply = true
            logger.notice("Authorizing termination; reason=\(reason, privacy: .public), modalReply=\(self.usesModalReply)")
            if usesModalReply {
                replyHandler()
            } else {
                terminateHandler()
            }
        }
    }
#endif

#if os(macOS)
    import CtrlxCore
    import CtrlxNetworking
    import Dependencies
    import DependenciesMacros
    import Foundation
    import Logging
    import UserNotifications

    /// Displays macOS desktop notifications — both for terminal notification
    /// escape sequences (OSC 9/777) detected in monitored tmux panes and for
    /// agent notifications pushed by a remote host while acting as its viewer.
    @DependencyClient
    public struct TerminalNotificationService: Sendable {
        /// Show a local desktop notification. Fired both for terminal escape
        /// sequences (OSC 9/777) in the app's own monitored panes and for agent
        /// notifications pushed by a remote host while acting as its viewer.
        /// When `hostId` is non-nil the notification came from that remote host,
        /// so tapping it reveals the remote session rather than a local pane.
        public var showNotification: @Sendable (
            _ paneId: String,
            _ notification: AgentNotificationPresentation,
            _ hostId: String?
        ) -> Void
        public var submitWorkflowNotification: @Sendable (_ notification: AgentNotificationPresentation) async throws -> Void
    }

    // MARK: - E2E Test Support

    public extension TerminalNotificationService {
        /// Factory for E2E tests — appends notifications to a log file instead of
        /// displaying desktop notifications, allowing test assertions on the file.
        static func e2eTest(logPath: String) -> TerminalNotificationService {
            let append: @Sendable (String, AgentNotificationPresentation, String?) -> Void = { paneId, notification, hostId in
                let title = notification.title
                let body = [notification.subtitle, notification.body].compactMap { $0 }.joined(separator: "\n")
                // Append the originating host only for viewer notifications
                // (hostId set) so scenarios can assert on them; local terminal
                // notifications keep the original three-field format.
                let origin = hostId.map { "|\($0)" } ?? ""
                let entry = "\(paneId)|\(title)|\(body)\(origin)\n"
                let data = Data(entry.utf8)

                if let handle = FileHandle(forWritingAtPath: logPath) {
                    defer { handle.closeFile() }
                    handle.seekToEndOfFile()
                    handle.write(data)
                } else {
                    FileManager.default.createFile(atPath: logPath, contents: data)
                }
            }
            return TerminalNotificationService(showNotification: append, submitWorkflowNotification: { notification in
                append("system", notification, nil)
            })
        }
    }

    extension TerminalNotificationService {
        package static func content(
            paneId: String,
            notification: AgentNotificationPresentation,
            hostId: String?
        ) -> UNMutableNotificationContent {
            let content = UNMutableNotificationContent()
            content.title = notification.title
            content.subtitle = notification.subtitle ?? ""
            content.body = notification.body
            content.sound = .default
            content.categoryIdentifier = "terminalNotification"
            var userInfo: [String: String] = ["paneId": paneId]
            if let hostId {
                userInfo["hostId"] = hostId
            }
            if let eventType = notification.eventType {
                userInfo["eventType"] = eventType
            }
            if let agentID = notification.agentID {
                userInfo.merge(agentID.notificationUserInfo) { _, current in current }
            }
            if let target = notification.orbiter {
                userInfo.merge(target.userInfo) { _, current in current }
            }
            if let workflow = notification.workflow {
                userInfo.merge(workflow.userInfo) { _, current in current }
                content.threadIdentifier = NotificationDelivery.threadIdentifier(workflow)
            }
            if let schedule = notification.schedule {
                userInfo.merge(schedule.userInfo) { _, current in current }
            }
            if let stableEventID = notification.stableEventID {
                userInfo["stableEventID"] = stableEventID
            }
            content.userInfo = userInfo
            return content
        }
    }

    // MARK: - DependencyKey

    extension TerminalNotificationService: DependencyKey {
        public static var previewValue: TerminalNotificationService {
            TerminalNotificationService(showNotification: { _, _, _ in }, submitWorkflowNotification: { _ in })
        }

        public static var liveValue: TerminalNotificationService {
            let handler = LiveNotificationHandler()
            return TerminalNotificationService(
                showNotification: { paneId, notification, hostId in
                    Task {
                        do { try await handler.show(paneId: paneId, notification: notification, hostId: hostId) }
                        catch { handlerLog(error) }
                    }
                },
                submitWorkflowNotification: { notification in
                    try await handler.show(paneId: "system", notification: notification, hostId: nil)
                }
            )
        }
    }

    private func handlerLog(_ error: Error) {
        Logger(label: "com.jicezeng.ctrlx.terminalnotification").warning("Notification submission failed: \(error)")
    }

    // MARK: - Live Implementation

    /// Actor that manages UNUserNotificationCenter permission and delivery.
    private actor LiveNotificationHandler {
        private let logger = Logger(label: "com.jicezeng.ctrlx.terminalnotification")
        private var isAuthorized = false
        private var hasRequestedPermission = false
        private var hasInstalledDelegate = false

        package func show(
            paneId: String,
            notification: AgentNotificationPresentation,
            hostId: String?
        ) async throws {
            await ensurePermission()
            guard isAuthorized else { throw AgentWorkflowError("Notifications are disabled for CtrlX in macOS System Settings.") }

            let content = TerminalNotificationService.content(paneId: paneId, notification: notification, hostId: hostId)

            let identifier = notification.stableEventID
                ?? notification.workflow.map(NotificationDelivery.threadIdentifier)
                ?? UUID().uuidString
            if notification.workflow != nil || notification.stableEventID != nil {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
            }
            let request = UNNotificationRequest(
                identifier: identifier,
                content: content,
                trigger: nil
            )

            try await UNUserNotificationCenter.current().add(request)
            logger.debug("Submitted terminal notification", metadata: [
                "paneId": "\(paneId)", "title": "\(notification.title)",
            ])
        }

        private func ensurePermission() async {
            let center = UNUserNotificationCenter.current()

            // Install delegate so notifications display even when the app is in the foreground.
            // UNUserNotificationCenter holds its delegate weakly, so ForegroundNotificationDelegate
            // retains itself via a static property.
            if !hasInstalledDelegate {
                hasInstalledDelegate = true
                await MainActor.run {
                    UNUserNotificationCenter.current().delegate = ForegroundNotificationDelegate.shared
                }
            }

            let settings = await center.notificationSettings()

            switch settings.authorizationStatus {
            case .authorized,
                 .provisional:
                isAuthorized = true
            case .notDetermined:
                guard !hasRequestedPermission else { return }
                hasRequestedPermission = true
                do {
                    isAuthorized = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                    logger.info("Notification permission \(isAuthorized ? "granted" : "denied")")
                } catch {
                    logger.warning("Failed to request notification permission: \(error)")
                }
            case .denied:
                if !hasRequestedPermission {
                    hasRequestedPermission = true
                    logger.info("Notification permission denied by user")
                }
            @unknown default:
                break
            }
        }
    }

    // MARK: - Foreground Notification Delegate

    /// Allows notifications to display as banners even when the app is in the foreground.
    /// Without this, macOS silently suppresses notifications for the active app.
    ///
    /// `@unchecked Sendable` is safe here because:
    /// - `onTapped` is `@MainActor`-isolated and only accessed from MainActor contexts
    /// - `willPresent` accesses no mutable state
    /// - `didReceive` hops to MainActor via `await MainActor.run` before touching `onTapped`
    final package class ForegroundNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
        package static let shared = ForegroundNotificationDelegate()

        @MainActor
        package static func install() {
            UNUserNotificationCenter.current().delegate = shared
        }

        /// Handler called on the main actor when a notification is tapped.
        /// `hostId` is non-nil when the notification came from a remote host
        /// (viewer mode), so the tap reveals that host's remote session.
        @MainActor package var onWorkflowTapped: ((_ target: AgentWorkflowNotificationTarget, _ hostId: String?) -> Void)?
        @MainActor package var onScheduleTapped: ((_ target: AgentScheduleNotificationTarget, _ hostId: String?) -> Void)?

        @MainActor package var onTapped: ((_ agentID: AgentID?, _ hostId: String?, _ orbiter: OrbiterNotificationTarget?) -> Void)?

        /// Handler called on the main actor when a trial-expiry alert
        /// (`userInfo["licenseAlert"] == true`) is tapped.
        @MainActor package var onLicenseAlertTapped: (() -> Void)?

        package func userNotificationCenter(
            _: UNUserNotificationCenter,
            willPresent _: UNNotification
        ) async -> UNNotificationPresentationOptions {
            [.banner, .sound]
        }

        package func userNotificationCenter(
            _: UNUserNotificationCenter,
            didReceive response: UNNotificationResponse
        ) async {
            let userInfo = response.notification.request.content.userInfo
            if userInfo[DashboardNotificationClient.userInfoKey] as? Bool == true {
                await MainActor.run {
                    NotificationCenter.default.post(name: DashboardNotificationClient.openNotification, object: nil)
                }
                return
            }

            if userInfo["licenseAlert"] as? Bool == true {
                // Schedule after didReceive returns — the system may reclaim focus
                // while this async method is still running.
                await MainActor.run {
                    let handler = onLicenseAlertTapped
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        handler?()
                    }
                }
                return
            }

            if let scheduleTarget = AgentScheduleNotificationTarget(userInfo: userInfo) {
                let hostId = userInfo["hostId"] as? String
                await MainActor.run {
                    let handler = onScheduleTapped
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        handler?(scheduleTarget, hostId)
                    }
                }
                return
            }

            if NotificationDelivery.isWorkflow(userInfo: userInfo), let target = AgentWorkflowNotificationTarget(userInfo: userInfo) {
                let hostId = userInfo["hostId"] as? String
                await MainActor.run {
                    let handler = onWorkflowTapped
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        handler?(target, hostId)
                    }
                }
                return
            }
            guard
                !NotificationDelivery.isWorkflow(userInfo: userInfo),
                userInfo["paneId"] != nil || userInfo["hostId"] != nil else { return }
            let agentID = AgentID(notificationUserInfo: userInfo)
            let orbiter = OrbiterNotificationTarget(userInfo: userInfo)
            let hostId = userInfo["hostId"] as? String
            // Schedule after didReceive returns — the system may reclaim focus
            // while this async method is still running.
            await MainActor.run {
                let handler = onTapped
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    handler?(agentID, hostId, orbiter)
                }
            }
        }
    }
#endif

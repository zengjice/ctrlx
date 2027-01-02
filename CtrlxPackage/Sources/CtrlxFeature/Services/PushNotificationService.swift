#if os(iOS)
    import CtrlxCommon
    import CtrlxNetworking
    import Dependencies
    import DependenciesMacros
    import Foundation
    import UIKit
    import UserNotifications

    /// A dependency for interacting with push notification system APIs.
    ///
    /// Wraps `UNUserNotificationCenter` and `UIApplication` so they can be controlled in tests.
    /// Use `@Dependency(PushNotificationClient.self)` to access it.
    @DependencyClient
    public struct PushNotificationClient: Sendable {
        /// Request notification authorization and return whether granted.
        public var requestAuthorization: @Sendable () async throws -> Bool = { false }

        /// Register for remote notifications with APNs.
        public var registerForRemoteNotifications: @Sendable () async -> Void

        /// Get current notification settings.
        public var getAuthorizationStatus: @Sendable () async -> UNAuthorizationStatus = { .notDetermined }

        /// Set the app badge count.
        public var setBadgeCount: @Sendable (_ count: Int) -> Void
    }

    // MARK: - DependencyKey

    extension PushNotificationClient: DependencyKey {
        public static var previewValue: PushNotificationClient {
            PushNotificationClient(
                requestAuthorization: { true },
                registerForRemoteNotifications: { },
                getAuthorizationStatus: { .authorized },
                setBadgeCount: { _ in }
            )
        }

        public static var liveValue: PushNotificationClient {
            PushNotificationClient(
                requestAuthorization: {
                    try await UNUserNotificationCenter.current()
                        .requestAuthorization(options: [.alert, .badge, .sound])
                },
                registerForRemoteNotifications: {
                    await UIApplication.shared.registerForRemoteNotifications()
                },
                getAuthorizationStatus: {
                    await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                },
                setBadgeCount: { count in
                    UNUserNotificationCenter.current().setBadgeCount(count)
                }
            )
        }
    }

    /// Manages push notification registration and token handling
    @Observable
    @MainActor
    final public class PushNotificationService: NSObject {
        // MARK: - Singleton

        public static let shared = PushNotificationService()

        // MARK: - Properties

        /// The raw device token data from APNs
        public private(set) var deviceToken: Data?

        /// The device token as a hex string, suitable for sending to server
        public private(set) var tokenString: String?

        public private(set) var registrationError: String?

        /// Current notification permission status
        public private(set) var permissionStatus: UNAuthorizationStatus = .notDetermined

        /// Deep link info from a tapped notification.
        public var pendingDeepLink: DeepLinkInfo?
        public var pendingDashboard = false
        public var pendingWorkflow: WorkflowDeepLink?
        public var pendingSchedule: ScheduleDeepLink?

        public struct WorkflowDeepLink: Equatable {
            public let target: AgentWorkflowNotificationTarget
            public let pairID: String
        }

        public struct ScheduleDeepLink: Equatable {
            public let target: AgentScheduleNotificationTarget
            public let pairID: String
        }

        /// Information needed to deep link to a specific session
        public struct DeepLinkInfo: Equatable {
            public let paneId: String
            public var agentID: AgentID? = nil
            public var orbiter: OrbiterNotificationTarget? = nil
            public let hostId: String
        }

        /// Whether we've successfully registered for remote notifications
        public var isRegistered: Bool {
            tokenString != nil
        }

        @ObservationIgnored
        @Dependency(PushNotificationClient.self) private var client

        // MARK: - Initialization

        override init() {
            super.init()
        }

        // MARK: - Public API

        /// Request notification permissions and register for remote notifications.
        ///
        /// In E2E mode we skip the system permission dialog (which would hang the
        /// scenario) and instead inject a deterministic synthetic device token.
        /// The relay needs *some* token in `pair.pushToken` to exercise the APNs
        /// dispatch path — scenarios that assert on badge aggregation rely on
        /// this so the relay can match sibling pairs by token.
        public func requestAuthorization() async throws {
            if CommandLine.arguments.contains("--e2e-test") {
                let synthetic = Self.syntheticDeviceToken()
                didRegisterForRemoteNotifications(deviceToken: synthetic)
                permissionStatus = .authorized
                return
            }

            registrationError = nil
            let granted = try await client.requestAuthorization()

            await updatePermissionStatus()

            if granted {
                await client.registerForRemoteNotifications()
            }
        }

        /// Deterministic 32-byte token used in E2E so scenarios know exactly
        /// which token the relay receives. The bytes themselves are arbitrary;
        /// what matters is that the same value is registered every run, which
        /// makes assertions stable.
        private static func syntheticDeviceToken() -> Data {
            // "e2e-ios-synthetic-token-........"  → 32 bytes when zero-padded
            var bytes = [UInt8](repeating: 0, count: 32)
            let marker = "e2eiossynthetictoken".utf8
            for (idx, byte) in marker.enumerated() where idx < bytes.count {
                bytes[idx] = byte
            }
            return Data(bytes)
        }

        /// Check and update current permission status
        public func updatePermissionStatus() async {
            permissionStatus = await client.getAuthorizationStatus()
        }

        /// Called from AppDelegate when device token is received
        public func didRegisterForRemoteNotifications(deviceToken: Data) {
            registrationError = nil
            self.deviceToken = deviceToken
            tokenString = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
        }

        /// Called from AppDelegate on registration failure
        public func didFailToRegisterForRemoteNotifications(error: Error) {
            registrationError = error.localizedDescription
            print("Failed to register for remote notifications: \(error.localizedDescription)")
            deviceToken = nil
            tokenString = nil
        }

        /// Clear token data (e.g., on unpair)
        public func clearToken() {
            registrationError = nil
            deviceToken = nil
            tokenString = nil
        }

        /// Reconcile the app icon with the foreground's complete Host snapshots.
        public func applyBadge(_ count: Int) {
            client.setBadgeCount(count)
        }

        // MARK: - Deep Linking

        /// Handle a notification response (user tapped on notification).
        public func handleNotificationResponse(_ response: UNNotificationResponse) {
            handleNotificationTap(userInfo: response.notification.request.content.userInfo)
        }

        func handleNotificationTap(userInfo: [AnyHashable: Any]) {
            if userInfo[DashboardNotificationClient.userInfoKey] as? Bool == true {
                pendingWorkflow = nil
                pendingSchedule = nil
                pendingDeepLink = nil
                pendingDashboard = true
                return
            }

            if let scheduleTarget = AgentScheduleNotificationTarget(userInfo: userInfo) {
                pendingDeepLink = nil
                pendingDashboard = false
                pendingWorkflow = nil
                pendingSchedule = nil
                if let pairID = userInfo["pairId"] as? String {
                    pendingSchedule = .init(target: scheduleTarget, pairID: pairID)
                }
                return
            }

            if NotificationDelivery.isWorkflow(userInfo: userInfo) {
                pendingDeepLink = nil
                pendingDashboard = false
                pendingWorkflow = nil
                pendingSchedule = nil
                if
                    let pairID = userInfo["pairId"] as? String,
                    let target = AgentWorkflowNotificationTarget(userInfo: userInfo) {
                    pendingWorkflow = .init(target: target, pairID: pairID)
                }
                return
            }
            pendingWorkflow = nil
            pendingSchedule = nil
            guard let hostId = userInfo["pairId"] as? String else { return }
            pendingDashboard = false
            pendingDeepLink = DeepLinkInfo(paneId: userInfo["paneId"] as? String ?? "", agentID: AgentID(notificationUserInfo: userInfo), orbiter: OrbiterNotificationTarget(userInfo: userInfo), hostId: hostId)
        }

        /// Consume the pending deep link, returning and clearing the deep link info.
        public func consumePendingDeepLink() -> DeepLinkInfo? {
            let deepLink = pendingDeepLink
            pendingDeepLink = nil
            return deepLink
        }
    }
#endif

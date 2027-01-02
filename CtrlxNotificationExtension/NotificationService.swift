import Crypto
import CtrlxEncryption
import CtrlxNetworking
import UserNotifications

/// Notification Service Extension that decrypts encrypted push notification payloads.
///
/// When a push notification arrives with `mutable-content: 1` and an encrypted payload,
/// this extension decrypts the notification content and updates the notification before
/// it's displayed to the user.
///
/// ## Requirements
/// - App Group entitlement matching the main app (for Keychain sharing)
/// - Keychain Access Group entitlement matching the main app
/// - CtrlxEncryption framework linked
class NotificationService: UNNotificationServiceExtension {
    /// Handler to call with the modified notification content
    var contentHandler: ((UNNotificationContent) -> Void)?

    /// The mutable copy of the notification content
    var bestAttemptContent: UNMutableNotificationContent?

    // MARK: - UNNotificationServiceExtension

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        bestAttemptContent = request.content.mutableCopy() as? UNMutableNotificationContent

        // Apply the default system sound to every delivery path (success,
        // decryption-failure, and timeout all deliver bestAttemptContent).
        // Without a sound, iOS would deliver the notification silently — no
        // tone and no haptic feedback.
        bestAttemptContent?.sound = .default

        Task {
            await decryptAndUpdateNotification(request: request)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        // Called just before the extension will be terminated.
        // Deliver the best attempt content (generic or partially modified).
        if let contentHandler, let content = bestAttemptContent {
            contentHandler(content)
        }
    }

    // MARK: - Decryption

    private func decryptAndUpdateNotification(request: UNNotificationRequest) async {
        guard let content = bestAttemptContent else {
            deliverWithFailure(reason: .noContent, hostName: nil)
            return
        }

        // Extract pairId from userInfo (identifies which Mac sent this notification)
        guard let pairId = request.content.userInfo["pairId"] as? String else {
            // Server should always include pairId - this is unexpected
            deliverWithFailure(reason: .missingPairId, hostName: nil)
            return
        }

        // Resolve the display name now so every failure path can show which
        // host the notification came from. Users often have multiple paired
        // Macs and need to know which one to act on when decryption fails.
        let hostName = PairedHostNameStore.displayName(for: pairId)

        // Extract encrypted payload from notification userInfo
        guard let encryptedBase64 = request.content.userInfo["encrypted"] as? String else {
            // Server should always send encrypted payloads - this is unexpected
            deliverWithFailure(reason: .missingEncryptedPayload, hostName: hostName)
            return
        }

        // Decode the encrypted payload
        guard let encryptedData = Data(base64Encoded: encryptedBase64) else {
            deliverWithFailure(reason: .base64DecodeFailed, hostName: hostName)
            return
        }

        let encryptedPayload: EncryptedPayload
        do {
            encryptedPayload = try JSONDecoder().decode(EncryptedPayload.self, from: encryptedData)
        } catch {
            deliverWithFailure(reason: .payloadDecodeFailed, hostName: hostName)
            return
        }

        // Load session key for this specific Mac from Keychain
        let keyManager = KeyManager(accessGroup: sharedKeychainAccessGroup)
        let sessionKeyData: Data?
        do {
            sessionKeyData = try await keyManager.loadSessionKey(for: pairId)
        } catch {
            deliverWithFailure(reason: .keychainError, hostName: hostName)
            return
        }

        guard let sessionKeyData else {
            deliverWithFailure(reason: .noSessionKey, hostName: hostName)
            return
        }

        // Create symmetric key and decrypt
        do {
            let symmetricKey = SymmetricKey(data: sessionKeyData)
            let decryptedData = try decryptPayload(encryptedPayload, using: symmetricKey)

            // Decode the notification content
            let notificationContent = try JSONDecoder().decode(NotificationContent.self, from: decryptedData)

            // Remove previous notifications for this session before showing the new one
            // This keeps only the most recent notification per pane/session
            if let workflow = notificationContent.workflow {
                await removePreviousWorkflowNotifications(pairID: notificationContent.pairId, target: workflow)
            } else if let agentID = notificationContent.agentID {
                await removePreviousNotifications(pairId: notificationContent.pairId, agentID: agentID)
            }

            // Update the notification with decrypted content
            content.title = notificationContent.title
            content.subtitle = notificationContent.subtitle ?? ""
            content.body = notificationContent.body

            applyRoutingUserInfo(from: notificationContent, to: content)

            // Actionable notifications (issue #710): when the push carries an
            // open-form action context, attach the matching category (action
            // buttons) and stash the context for the app's action handler.
            // Only the NSE can do this — the category depends on the encrypted
            // content, which the relay and APNs never see.
            if let action = notificationContent.action, action.agent?.agentID == notificationContent.agentID, action.agent != nil {
                await applyActionContext(action, to: content)
            }

            contentHandler?(content)
        } catch let error as DecryptionError {
            switch error {
            case .versionMismatch:
                deliverWithFailure(reason: .versionMismatch, hostName: hostName)
            case .invalidPayload:
                deliverWithFailure(reason: .decryptionFailed, hostName: hostName)
            }
        } catch {
            deliverWithFailure(reason: .decryptionFailed, hostName: hostName)
        }
    }

    /// Attaches the action-button category for an open-form context and stores
    /// the context in `userInfo` so a tap on an action can be answered by the
    /// app without opening it (issue #710).
    ///
    /// Permission forms use the static categories the app registers at launch —
    /// they are merge-registered here too, covering pushes that arrive before
    /// the app ever launched. Question forms need a per-notification dynamic
    /// category because the action titles are the option labels.
    private func applyActionContext(
        _ action: NotificationActionContext,
        to content: UNMutableNotificationContent
    ) async {
        guard
            let contextData = try? JSONEncoder().encode(action),
            let contextJSON = String(data: contextData, encoding: .utf8),
            // A context that can't offer actions (e.g. a version-skewed host
            // sent an empty question list) degrades to a plain notification.
            let (categoryId, dynamicCategory) = NotificationActionCategories.initialCategory(for: action)
        else { return }

        let toRegister = dynamicCategory.map { [$0] } ?? NotificationActionCategories.permissionCategories
        await NotificationActionCategories.registerMerging(toRegister)

        content.categoryIdentifier = categoryId
        content.userInfo[NotificationUserInfoKey.actionContext] = contextJSON

        // Older Hosts sent only a question count. Preserve the first question
        // when already included by the Host; otherwise append it for the buttons.
        if let questionLine = action.numberedQuestionBody(at: 0), !content.body.hasPrefix("(1/") {
            content.body += "\n\(questionLine)"
        }
    }

    private func decryptPayload(_ payload: EncryptedPayload, using symmetricKey: SymmetricKey) throws -> Data {
        // Verify protocol version
        guard payload.version == encryptionProtocolVersion else {
            throw DecryptionError.versionMismatch
        }

        // Decrypt using ChaChaPoly
        let sealedBox = try ChaChaPoly.SealedBox(combined: payload.ciphertext)
        return try ChaChaPoly.open(sealedBox, using: symmetricKey)
    }

    /// Removes any previously delivered notifications for the same pane/session.
    /// This ensures only the most recent notification per session is shown.
    private func removePreviousNotifications(pairId: String, agentID: AgentID) async {
        let center = UNUserNotificationCenter.current()
        let deliveredNotifications = await center.deliveredNotifications()

        let identifiersToRemove = deliveredNotifications
            .filter {
                NotificationDelivery.matchesAgent(
                    userInfo: $0.request.content.userInfo, pairId: pairId, agentID: agentID
                )
            }
            .map(\.request.identifier)

        if !identifiersToRemove.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: identifiersToRemove)
        }
    }

    private func removePreviousWorkflowNotifications(pairID: String, target: AgentWorkflowNotificationTarget) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let identifiers = delivered.filter {
            NotificationDelivery.matchesWorkflow(userInfo: $0.request.content.userInfo, pairID: pairID, target: target)
        }.map(\.request.identifier)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    private func applyRoutingUserInfo(
        from notificationContent: NotificationContent,
        to content: UNMutableNotificationContent
    ) {
        content.userInfo["eventType"] = notificationContent.eventType
        content.userInfo["decrypted"] = true
        if let workflow = notificationContent.workflow {
            for (key, value) in workflow.userInfo {
                content.userInfo[key] = value
            }
            content.threadIdentifier = NotificationDelivery.threadIdentifier(workflow)
        }
        if let schedule = notificationContent.schedule {
            for (key, value) in schedule.userInfo {
                content.userInfo[key] = value
            }
        }
        if let stableEventID = notificationContent.stableEventID {
            content.userInfo["stableEventID"] = stableEventID
        }
        if let target = notificationContent.orbiter {
            for (key, value) in target.userInfo {
                content.userInfo[key] = value
            }
        }
        if let agentID = notificationContent.agentID {
            for (key, value) in agentID.notificationUserInfo {
                content.userInfo[key] = value
            }
        }
        content.userInfo["pairId"] = notificationContent.pairId
        if let paneId = notificationContent.paneId {
            content.userInfo["paneId"] = paneId
        }
    }

    private func deliverWithFailure(reason: DecryptionFailureReason, hostName: String?) {
        guard let contentHandler, let content = bestAttemptContent else {
            return
        }

        content.title = hostName ?? "Encrypted Message"
        content.body = reason.userMessage
        content.userInfo["decrypted"] = false
        content.userInfo["failureReason"] = reason.rawValue

        contentHandler(content)
    }
}

// MARK: - Errors

private enum DecryptionError: Error {
    case versionMismatch
    case invalidPayload
}

/// Reasons why decryption failed, with user-facing messages for debugging
private enum DecryptionFailureReason: String {
    case noContent = "no_content"
    case missingPairId = "missing_pair_id"
    case missingEncryptedPayload = "missing_encrypted_payload"
    case base64DecodeFailed = "base64_decode_failed"
    case payloadDecodeFailed = "payload_decode_failed"
    case keychainError = "keychain_error"
    case noSessionKey = "no_session_key"
    case versionMismatch = "version_mismatch"
    case decryptionFailed = "decryption_failed"

    var userMessage: String {
        switch self {
        case .noContent:
            return "Unable to process notification"
        case .missingPairId:
            return "Missing Mac identifier"
        case .missingEncryptedPayload:
            return "Missing encrypted payload"
        case .base64DecodeFailed:
            return "Corrupted payload (base64)"
        case .payloadDecodeFailed:
            return "Corrupted payload (format)"
        case .keychainError:
            return "Keychain access failed"
        case .noSessionKey:
            return "No encryption session - re-pair devices"
        case .versionMismatch:
            return "Protocol version mismatch - update app"
        case .decryptionFailed:
            return "Decryption failed - re-pair devices"
        }
    }
}

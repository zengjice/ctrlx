#if os(macOS)
    import AppKit
    import Darwin
    import Dependencies
    import DependenciesMacros
    import Foundation

    @DependencyClient
    package struct InstallerQuitRequestClient: Sendable {
        package var rejectionReason: @MainActor @Sendable () -> String? = { nil }
        package var isInstallerQuitRequest: @MainActor @Sendable () -> Bool = { false }
    }

    extension InstallerQuitRequestClient: DependencyKey {
        package static let liveValue = Self(
            rejectionReason: {
                @Dependency(\.date.now) var now
                let event = NSAppleEventManager.shared().currentAppleEvent
                let sender = event?.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value
                return rejectionReason(event: event, now: now, senderPID: sender) { pid in
                    kill(pid, 0) == 0 || errno == EPERM
                }
            },
            isInstallerQuitRequest: {
                isInstallerQuitEvent(NSAppleEventManager.shared().currentAppleEvent)
            }
        )
        package static let testValue = Self(rejectionReason: { nil }, isInstallerQuitRequest: { false })

        /// Installer scripts send this optional parameter as epoch seconds.
        package static let deadlineKeyword: AEKeyword = 0x6378646C // cxdl

        @MainActor
        package static func isInstallerQuitEvent(_ event: NSAppleEventDescriptor?) -> Bool {
            guard
                let event,
                event.eventClass == kCoreEventClass,
                event.eventID == kAEQuitApplication,
                event.paramDescriptor(forKeyword: deadlineKeyword) != nil else { return false }
            return true
        }

        @MainActor
        package static func rejectionReason(event: NSAppleEventDescriptor?, now: Date, senderPID: Int32?, isProcessRunning: (Int32) -> Bool) -> String? {
            guard
                let event, event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication,
                let deadline = event.paramDescriptor(forKeyword: deadlineKeyword) else { return nil }
            guard let raw = deadline.stringValue, let expires = TimeInterval(raw), expires.isFinite else {
                return "Installer Quit request has an invalid deadline."
            }
            guard expires > now.timeIntervalSince1970 else {
                return "Installer Quit request expired before cleanup started."
            }
            guard
                let pid = senderPID,
                pid > 0, isProcessRunning(pid) else {
                return "Installer Quit request sender is no longer running."
            }
            return nil
        }
    }
#endif

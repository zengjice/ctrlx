import CtrlxCommon
import CtrlxEncryption
import CtrlxFeature
import CtrlxNetworking
import Dependencies
import SwiftUI

@main
struct CtrlxApp: App {
    @UIApplicationDelegateAdaptor(AppDelegateHandler.self) var appDelegate

    init() {
        // Bootstrap logging FIRST, before any Logger instances are created
        // Log level is determined by LOG_LEVEL env var (default: warning)
        LoggingConfiguration.bootstrap()

        // E2E test support: override reported app version and min required partner version
        if let idx = CommandLine.arguments.firstIndex(of: "--app-version"),
           idx + 1 < CommandLine.arguments.count
        {
            VersionCompatibility.appVersionOverride = CommandLine.arguments[idx + 1]
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--min-required-partner-version"),
           idx + 1 < CommandLine.arguments.count
        {
            VersionCompatibility.minRequiredPartnerVersionOverride = CommandLine.arguments[idx + 1]
        }

        // E2E test support: use in-memory storage to avoid polluting real UserDefaults/Keychain
        if CommandLine.arguments.contains("--e2e-test") {
            let restartStorage = E2EPersistentStorage.fromArguments()
            let prefs = restartStorage?.preferences ?? PreferencesService.inMemory()

            // E2E test support: override server URL via launch argument
            if let idx = CommandLine.arguments.firstIndex(of: "--server-url"),
               idx + 1 < CommandLine.arguments.count
            {
                prefs.setString(CommandLine.arguments[idx + 1], IOSSettings.Keys.externalServerURL.rawValue)
            }

            prepareDependencies {
                $0[PreferencesService.self] = prefs
                $0[SecretsService.self] = restartStorage?.secrets ?? .inMemory()
            }

            #if DEBUG
                TestAccessibilityServer.startIfNeeded()
            #endif
        }
        #if DEBUG
            if CommandLine.arguments.contains("--ui-test-room-tabbar") {
                IOSTabBarUITestHostView.prepareTestDependencies()
            } else if CommandLine.arguments.contains("--ui-test-room-notes") {
                IOSRoomNotesUITestHostView.prepareTestDependencies()
            }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
                if CommandLine.arguments.contains("--ui-test-room-tabbar") {
                    IOSTabBarUITestHostView()
                } else if CommandLine.arguments.contains("--ui-test-room-notes") {
                    IOSRoomNotesUITestHostView()
                } else {
                    ContentView()
                }
            #else
                ContentView()
            #endif
        }
    }
}

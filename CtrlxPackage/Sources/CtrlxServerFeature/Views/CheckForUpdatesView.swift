import CtrlxServerRuntime
import AppKit
import CtrlxNetworking
import SwiftUI

public struct CheckForUpdatesView: View {
    private let coordinator: AppCoordinator
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        let service = coordinator.ctrlXAppUpdateService
        let state = service.state

        if service.isInstalling || state.phase == .installing {
            Button(installationStatus(for: state)) { }
                .disabled(true)
            Button("Show Update Progress...") {
                presentUpdateProgress()
            }
        } else if state.phase == .checking {
            Button("Checking for Updates...") { }
                .disabled(true)
        } else if state.updateAvailable {
            if state.canInstall {
                Button("Update CtrlX to \(state.latestDisplayVersion)...") {
                    presentAvailableUpdate(state)
                }
            } else {
                Button("Review CtrlX \(state.latestDisplayVersion) Update in Settings...") {
                    openUpdateSettings()
                }
            }
            Button("Check for Updates Again") {
                checkForUpdates()
            }
        } else {
            if state.phase == .upToDate {
                Button("CtrlX \(state.latestDisplayVersion) is up to date") { }
                    .disabled(true)
            } else if state.phase == .failed {
                Button("Update Check Failed — Review in Settings...") {
                    openUpdateSettings()
                }
            }

            Button("Check for Updates...") {
                checkForUpdates()
            }
        }
    }

    private func installationStatus(for state: CtrlXAppUpdateState) -> String {
        if state.phase == .installing {
            return "Installing CtrlX \(state.latestDisplayVersion)..."
        }
        return "Preparing CtrlX \(state.latestDisplayVersion) Update..."
    }

    private func checkForUpdates() {
        Task { @MainActor in
            await coordinator.ctrlXAppUpdateService.refresh()
            presentCheckResult(coordinator.ctrlXAppUpdateService.state)
        }
    }

    private func presentCheckResult(_ state: CtrlXAppUpdateState) {
        if state.updateAvailable {
            presentAvailableUpdate(state)
        } else if state.phase == .upToDate {
            presentUpToDate(state)
        } else if state.phase == .failed {
            presentCheckFailure(state)
        }
    }

    private func presentAvailableUpdate(_ state: CtrlXAppUpdateState) {
        guard state.canInstall else {
            openUpdateSettings()
            return
        }

        var message = """
        CtrlX will download and verify the update, then quit and relaunch automatically. \
        Save your work before continuing.
        """
        if let error = state.error {
            message += "\n\nThe last check reported: \(error)"
        }
        let style: NSAlert.Style = state.error != nil ? .warning : .informational
        Task { @MainActor in
            let confirmed = await MacNonBlockingAlert.present(
                title: "Update CtrlX to \(state.latestDisplayVersion)?",
                message: message,
                style: style,
                primaryButton: "Update and Relaunch",
                secondaryButton: "Cancel"
            )
            guard confirmed else { return }
            presentUpdateProgress()
            installAvailableUpdate(state)
        }
    }

    private func installAvailableUpdate(_ state: CtrlXAppUpdateState) {
        guard let version = state.latestVersion, let build = state.latestBuild else { return }
        Task { @MainActor in
            // The service publishes failures through `installationError`, which
            // the foreground progress window presents with a retry action.
            try? await coordinator.ctrlXAppUpdateService.install(version: version, build: build)
        }
    }

    private func presentUpdateProgress() {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: CtrlXAppUpdateProgressView.windowID)
        NSApp.activate()
    }

    private func presentUpToDate(_ state: CtrlXAppUpdateState) {
        Task { @MainActor in
            _ = await MacNonBlockingAlert.present(
                title: "CtrlX is up to date",
                message: "Version \(state.latestDisplayVersion) is the latest available version.",
                style: .informational,
                primaryButton: "OK"
            )
        }
    }

    private func presentCheckFailure(_ state: CtrlXAppUpdateState) {
        presentFailure(
            title: "Could not check for updates",
            message: state.error ?? "The update check failed for an unknown reason."
        )
    }

    private func presentFailure(title: String, message: String) {
        Task { @MainActor in
            let openSettingsAction = await MacNonBlockingAlert.present(
                title: title,
                message: message,
                style: .warning,
                primaryButton: "Review in Settings...",
                secondaryButton: "OK"
            )
            if openSettingsAction {
                openUpdateSettings()
            }
        }
    }

    private func openUpdateSettings() {
        coordinator.settings.selectedSettingsTab = .about
        openSettings()
    }
}

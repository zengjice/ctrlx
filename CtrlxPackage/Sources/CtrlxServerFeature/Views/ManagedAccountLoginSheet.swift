#if os(macOS)
    import ClaudeCodePluginCore
    import CodexPluginCore
    import CtrlxCommon
    import CtrlxNetworking
    import CtrlxVaultCore
    import CtrlxVaultProtocol
    import Darwin
    import Dependencies
    import Foundation
    import SwiftUI

    /// Tracks in-flight login cancellation/cleanup tasks in a per-plugin FIFO
    /// chain and records any failed temporary directory cleanup so neither an
    /// immediate retry after Cancel nor repeated close/reopen sequences can
    /// deadlock or allocate a second directory before prior attempts exit and
    /// clean up.
    @MainActor
    final class ManagedAccountLoginCleanupGate {
        private var blockedPathsByPlugin: [String: String] = [:]
        private var tailTaskByPlugin: [String: (id: UUID, task: Task<Void, Never>)] = [:]

        func blockedPath(for pluginID: String) -> String? {
            blockedPathsByPlugin[pluginID]
        }

        func hasInFlightAttempt(for pluginID: String) -> Bool {
            tailTaskByPlugin[pluginID] != nil
        }

        @discardableResult
        func enqueueAttempt(
            id: UUID = UUID(),
            for pluginID: String,
            operation: @escaping @MainActor (_ predecessor: Task<Void, Never>?) async -> Void
        ) -> Task<Void, Never> {
            let predecessor = tailTaskByPlugin[pluginID]?.task
            let task = Task { @MainActor in
                defer {
                    if self.tailTaskByPlugin[pluginID]?.id == id {
                        self.tailTaskByPlugin.removeValue(forKey: pluginID)
                    }
                }
                await operation(predecessor)
            }
            tailTaskByPlugin[pluginID] = (id: id, task: task)
            return task
        }

        @discardableResult
        func cleanupFailedDirectory(
            at path: String,
            for pluginID: String,
            removeItem: (String) throws -> Void = { try FileManager.default.removeItem(atPath: $0) }
        ) -> String? {
            if let error = ManagedAccountLoginSheet.cleanupFailedLoginDirectory(at: path, removeItem: removeItem) {
                blockedPathsByPlugin[pluginID] = path
                return error
            }
            if blockedPathsByPlugin[pluginID] == path {
                blockedPathsByPlugin.removeValue(forKey: pluginID)
            }
            return nil
        }

        func ensureReadyForNewAttempt(
            for pluginID: String,
            after predecessor: Task<Void, Never>?,
            removeItem: (String) throws -> Void = { try FileManager.default.removeItem(atPath: $0) }
        ) async -> (path: String, error: String)? {
            await predecessor?.value
            guard let blockedPath = blockedPathsByPlugin[pluginID] else { return nil }
            if let error = ManagedAccountLoginSheet.cleanupFailedLoginDirectory(at: blockedPath, removeItem: removeItem) {
                return (blockedPath, error)
            }
            blockedPathsByPlugin.removeValue(forKey: pluginID)
            return nil
        }
    }

    /// Guided one-click native subscription login wizard for Codex, Claude Code,
    /// and Antigravity. Allocates an isolated directory (`~/.ctrlx/a/cN`, `kN`,
    /// or `gN`), runs native CLI login with scrubbed API env vars, streams output
    /// live, rejects duplicate official accounts, auto-installs the CtrlX Plugin
    /// Hook, and triggers an immediate quota refresh.
    @MainActor
    struct ManagedAccountLoginSheet: View {
        let pluginID: String
        let commandPath: String
        let onAdded: () -> Void

        @Environment(AppCoordinator.self) private var coordinator
        @Environment(\.dismiss) private var dismiss
        @Dependency(LoginShellPath.self) private var loginShellPath

        @State private var alias = ""
        @State private var phase: Phase = .ready
        @State private var outputLog = ""
        @State private var errorMessage: String?
        @State private var addedSummary: String?
        @State private var hookInstallWarning: String?
        @State private var identityUnverifiedWarning: String?
        @State private var registeredProfile: ManagedAccountProfile?
        @State private var isRetryingHookInstall = false
        @State private var runningProcess: Process?
        @State private var activeInputChannel: LoginInputChannel?
        @State private var stdinResponse = ""
        @State private var interactivePromptState = InteractivePromptState()
        @State private var antigravityFallbackOffer: AntigravityFallbackOffer = .none
        @State private var activeAttemptID: UUID?
        @State private var cancelledAttemptID: UUID?
        @State private var cancelKillTask: Task<Void, Never>?
        @State private var isSheetDismissed = false

        private enum Phase: Equatable {
            case ready
            case loggingIn
            case cancelling
            case verifying
            case succeeded
            case failed
        }

        private var plugin: ManagedAccountPlugin? {
            ManagedAccountPlugin(rawValue: pluginID)
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Symbols.shield.image.foregroundStyle(.tint)
                    Text("Add \(plugin?.displayName ?? pluginID) Subscription Account")
                        .font(.headline)
                }

                Text("CtrlX creates an isolated configuration directory and launches the official CLI login flow in your browser. Your existing default login is never modified.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if phase == .ready || phase == .failed {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Account alias")
                            .font(.subheadline.weight(.medium))
                        TextField("e.g. Work Pro, Personal, Studio Max", text: $alias)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: alias) { _, _ in
                                let blockedPath = plugin.flatMap { coordinator.managedAccountLoginGate.blockedPath(for: $0.pluginID) }
                                let updated = Self.stateAfterAliasEdit(
                                    currentOffer: antigravityFallbackOffer,
                                    currentErrorMessage: errorMessage,
                                    blockedCleanupDirectoryPath: blockedPath
                                )
                                antigravityFallbackOffer = updated.fallbackOffer
                                errorMessage = updated.errorMessage
                            }
                            .onSubmit {
                                if canStart {
                                    let useStandard = Self.shouldUseLegacyConsumerLoginOnAliasSubmit(offer: antigravityFallbackOffer)
                                    launchLoginAttempt(useAntigravityLegacyConsumerLogin: useStandard)
                                }
                            }
                            .accessibilityIdentifier("managedAccountAliasField")
                    }
                }

                if !outputLog.isEmpty || phase == .loggingIn || phase == .cancelling || phase == .verifying {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            if phase == .loggingIn || phase == .cancelling || phase == .verifying {
                                ProgressView().controlSize(.small)
                            }
                            Text(statusHeading)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        ScrollViewReader { scrollProxy in
                            ScrollView {
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(outputLog.isEmpty ? "Waiting for CLI output…" : outputLog)
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(8)
                                    Color.clear
                                        .frame(height: 1)
                                        .id("managedAccountLoginLogBottom")
                                }
                            }
                            .frame(height: 150)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                            .onChange(of: outputLog) { _, _ in
                                scrollProxy.scrollTo("managedAccountLoginLogBottom", anchor: .bottom)
                            }
                        }

                        if phase == .loggingIn,
                           activeInputChannel != nil,
                           let promptKind = interactivePromptState.activePromptKind(for: outputLog) {
                            HStack(spacing: 8) {
                                if promptKind == .sensitiveCode {
                                    SecureField("Paste authorization or verification code…", text: $stdinResponse)
                                        .textFieldStyle(.roundedBorder)
                                        .onSubmit {
                                            sendStdinResponse()
                                        }
                                        .accessibilityIdentifier("managedAccountLoginStdinSecureField")
                                } else {
                                    TextField("Enter selection (e.g. 1) or response…", text: $stdinResponse)
                                        .textFieldStyle(.roundedBorder)
                                        .onSubmit {
                                            sendStdinResponse()
                                        }
                                        .accessibilityIdentifier("managedAccountLoginStdinField")
                                }
                                Button("Send") {
                                    sendStdinResponse()
                                }
                                .disabled(stdinResponse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                .accessibilityIdentifier("managedAccountLoginStdinSend")
                            }
                        }
                    }
                }

                if let errorMessage {
                    Label(errorMessage, symbol: .exclamationmarkTriangle)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let addedSummary {
                    Label(addedSummary, symbol: .checkmarkCircleFill)
                        .font(.callout)
                        .foregroundStyle(.green)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let identityUnverifiedWarning {
                    Label(identityUnverifiedWarning, symbol: .exclamationmarkTriangle)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let hookInstallWarning {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(hookInstallWarning, symbol: .exclamationmarkTriangle)
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(isRetryingHookInstall ? "Retrying Hook Install…" : "Retry Hook Install") {
                            Task { await retryHookInstall() }
                        }
                        .controlSize(.small)
                        .disabled(isRetryingHookInstall)
                    }
                }

                Divider()

                HStack {
                    if phase == .loggingIn {
                        Button("Cancel Login", role: .destructive) {
                            cancelLogin(dismissed: false)
                        }
                    } else if phase == .cancelling {
                        Button("Cancelling…") { }
                            .disabled(true)
                    } else {
                        Button(phase == .succeeded ? "Done" : "Cancel") {
                            if phase == .succeeded {
                                onAdded()
                            }
                            dismiss()
                        }
                        .keyboardShortcut(.cancelAction)
                    }
                    Spacer()
                    if phase == .ready || phase == .failed {
                        switch antigravityFallbackOffer {
                        case .primary:
                            Button("Retry") {
                                launchLoginAttempt(useAntigravityLegacyConsumerLogin: false)
                            }
                            .disabled(!canStart)
                            .accessibilityIdentifier("managedAccountRetryDefaultLogin")

                            Button("Continue with Standard Google Login") {
                                launchLoginAttempt(useAntigravityLegacyConsumerLogin: true)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canStart)
                            .keyboardShortcut(.defaultAction)
                            .accessibilityIdentifier("managedAccountStandardGoogleLogin")

                        case .secondary:
                            Button("Try Standard Google Login") {
                                launchLoginAttempt(useAntigravityLegacyConsumerLogin: true)
                            }
                            .disabled(!canStart)
                            .accessibilityIdentifier("managedAccountStandardGoogleLogin")

                            Button("Retry") {
                                launchLoginAttempt(useAntigravityLegacyConsumerLogin: false)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canStart)
                            .keyboardShortcut(.defaultAction)
                            .accessibilityIdentifier("managedAccountRetryDefaultLogin")

                        case .none:
                            Button("Start Login") {
                                launchLoginAttempt(useAntigravityLegacyConsumerLogin: false)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canStart)
                            .keyboardShortcut(.defaultAction)
                            .accessibilityIdentifier("managedAccountStartLogin")
                        }
                    }
                }
            }
            .padding(20)
            .frame(width: 480)
            .onAppear {
                isSheetDismissed = false
                if let plugin,
                   let blockedPath = coordinator.managedAccountLoginGate.blockedPath(for: plugin.pluginID) {
                    if coordinator.managedAccountLoginGate.hasInFlightAttempt(for: plugin.pluginID) {
                        phase = .failed
                        antigravityFallbackOffer = .none
                        errorMessage = "CtrlX could not clean up the previous temporary directory at \(blockedPath). Remove it manually before retrying."
                    } else if let cleanupError = coordinator.managedAccountLoginGate.cleanupFailedDirectory(
                        at: blockedPath,
                        for: plugin.pluginID
                    ) {
                        phase = .failed
                        antigravityFallbackOffer = .none
                        errorMessage = "CtrlX still cannot clean up the previous temporary directory at \(blockedPath) (\(cleanupError)). Remove it manually before retrying."
                    }
                }
            }
            .onDisappear {
                isSheetDismissed = true
                if activeAttemptID != nil {
                    cancelLogin(dismissed: true)
                }
            }
        }

        private var canStart: Bool {
            !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && plugin != nil
        }

        private var statusHeading: String {
            switch phase {
            case .ready: "Ready"
            case .loggingIn: "Complete sign-in in the browser window…"
            case .cancelling: "Cancelling login and cleaning up…"
            case .verifying: "Verifying account, checking duplicates, and installing CtrlX hooks…"
            case .succeeded: "Account ready"
            case .failed: "Login did not complete"
            }
        }

        private func isAttemptCancelled(_ attemptID: UUID) -> Bool {
            cancelledAttemptID == attemptID || activeAttemptID != attemptID || isSheetDismissed
        }

        private func cancelLogin(dismissed: Bool) {
            guard let currentID = activeAttemptID else { return }
            cancelledAttemptID = currentID
            activeInputChannel?.close()
            activeInputChannel = nil
            stdinResponse = ""
            interactivePromptState = InteractivePromptState()
            antigravityFallbackOffer = .none
            if !dismissed {
                phase = .cancelling
            }
            if let proc = runningProcess, cancelKillTask == nil {
                cancelKillTask = Self.terminateProcess(proc)
            }
        }

        private func finishCancelledAttempt(
            attemptID: UUID,
            plugin: ManagedAccountPlugin,
            allocatedPath: String?
        ) {
            let cleanupError = allocatedPath.flatMap {
                coordinator.managedAccountLoginGate.cleanupFailedDirectory(at: $0, for: plugin.pluginID)
            }
            if activeAttemptID == attemptID {
                activeAttemptID = nil
            }
            guard !isSheetDismissed else { return }
            phase = .failed
            antigravityFallbackOffer = .none
            if let cleanupError, let path = allocatedPath {
                errorMessage = "Sign-in was cancelled, and CtrlX could not clean up the temporary directory at \(path) (\(cleanupError)). Remove it manually before retrying."
            } else {
                errorMessage = "Sign-in was cancelled."
            }
        }

        private func sendStdinResponse() {
            let trimmed = stdinResponse.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let channel = activeInputChannel,
                  let promptKind = interactivePromptState.activePromptKind(for: outputLog) else { return }
            stdinResponse = ""
            if channel.sendLine(trimmed) {
                outputLog += interactivePromptState.recordSubmission(
                    input: trimmed,
                    promptKind: promptKind,
                    currentOutputLog: outputLog
                )
            }
        }

        private func launchLoginAttempt(useAntigravityLegacyConsumerLogin: Bool = false) {
            guard let plugin,
                  activeAttemptID == nil,
                  phase == .ready || phase == .failed else { return }
            let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedAlias.isEmpty else { return }

            let attemptID = UUID()
            activeAttemptID = attemptID
            cancelledAttemptID = nil
            errorMessage = nil
            addedSummary = nil
            hookInstallWarning = nil
            identityUnverifiedWarning = nil
            registeredProfile = nil
            antigravityFallbackOffer = .none
            stdinResponse = ""
            interactivePromptState = InteractivePromptState()
            outputLog = ""
            phase = .loggingIn

            let gate = coordinator.managedAccountLoginGate
            gate.enqueueAttempt(id: attemptID, for: plugin.pluginID) { predecessor in
                await runLoginAttempt(
                    attemptID: attemptID,
                    plugin: plugin,
                    trimmedAlias: trimmedAlias,
                    useAntigravityLegacyConsumerLogin: useAntigravityLegacyConsumerLogin,
                    predecessor: predecessor
                )
            }
        }

        private func runLoginAttempt(
            attemptID: UUID,
            plugin: ManagedAccountPlugin,
            trimmedAlias: String,
            useAntigravityLegacyConsumerLogin: Bool,
            predecessor: Task<Void, Never>?
        ) async {
            let gate = coordinator.managedAccountLoginGate
            defer {
                cancelKillTask?.cancel()
                cancelKillTask = nil
                if activeAttemptID == attemptID {
                    activeAttemptID = nil
                }
            }

            if let blocked = await gate.ensureReadyForNewAttempt(
                for: plugin.pluginID,
                after: predecessor
            ) {
                guard !isSheetDismissed else { return }
                phase = .failed
                antigravityFallbackOffer = .none
                errorMessage = "CtrlX still cannot clean up the temporary directory at \(blocked.path) (\(blocked.error)). Remove it manually before retrying."
                return
            }
            if isAttemptCancelled(attemptID) {
                finishCancelledAttempt(attemptID: attemptID, plugin: plugin, allocatedPath: nil)
                return
            }

            let cliCommand = commandPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? plugin.defaultCommand
                : commandPath
            let inheritedEnv = ProcessInfo.processInfo.environment
            let effectivePath = ProcessRunner.effectivePath(
                resolved: loginShellPath.resolve(),
                inherited: inheritedEnv["PATH"]
            )
            var verificationEnv = inheritedEnv
            verificationEnv["PATH"] = effectivePath
            verificationEnv.removeValue(forKey: ManagedAccountPlugin.antigravity.homeEnvironmentVariable)

            if plugin == .antigravity {
                let envSnapshot = verificationEnv
                let verifyLegacy = useAntigravityLegacyConsumerLogin
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try AntigravityAccountProbe.verifyManagedIsolation(
                            executable: cliCommand,
                            environment: envSnapshot
                        )
                        if verifyLegacy {
                            try AntigravityAccountProbe.verifyLegacyConsumerIsolation(
                                executable: cliCommand,
                                environment: envSnapshot
                            )
                        }
                    }.value
                } catch {
                    if isAttemptCancelled(attemptID) {
                        finishCancelledAttempt(attemptID: attemptID, plugin: plugin, allocatedPath: nil)
                        return
                    }
                    phase = .failed
                    errorMessage = error.localizedDescription
                    return
                }
                if isAttemptCancelled(attemptID) {
                    finishCancelledAttempt(attemptID: attemptID, plugin: plugin, allocatedPath: nil)
                    return
                }
            }

            let registry = AccountRegistry()
            var profile: ManagedAccountProfile
            do {
                profile = try registry.allocateAccount(pluginID: plugin.pluginID, alias: trimmedAlias)
            } catch {
                if isAttemptCancelled(attemptID) {
                    finishCancelledAttempt(attemptID: attemptID, plugin: plugin, allocatedPath: nil)
                    return
                }
                phase = .failed
                errorMessage = error.localizedDescription
                return
            }
            if isAttemptCancelled(attemptID) {
                finishCancelledAttempt(attemptID: attemptID, plugin: plugin, allocatedPath: profile.path)
                return
            }

            let env = Self.prepareLoginEnvironment(
                plugin: plugin,
                configDirectoryPath: profile.path,
                effectivePath: effectivePath,
                baseEnvironment: inheritedEnv,
                useAntigravityLegacyConsumerLogin: useAntigravityLegacyConsumerLogin
            )
            let loginArguments = plugin.managedDirectoryPrefixArguments(configDirectoryPath: profile.path)
                + plugin.loginArguments

            let loginResult = await Self.runLoginProcess(
                command: cliCommand,
                arguments: loginArguments,
                environment: env,
                onProcessStarted: { process, inputChannel in
                    await MainActor.run {
                        if !isAttemptCancelled(attemptID), phase == .loggingIn {
                            runningProcess = process
                            activeInputChannel = inputChannel
                        } else {
                            inputChannel.close()
                            cancelKillTask?.cancel()
                            cancelKillTask = Self.terminateProcess(process)
                        }
                    }
                },
                onOutputChunk: { chunk in
                    await MainActor.run {
                        guard !isAttemptCancelled(attemptID) else { return }
                        interactivePromptState.recordCLIOutputChunk(chunk)
                        outputLog += chunk
                    }
                }
            )
            cancelKillTask?.cancel()
            cancelKillTask = nil
            activeInputChannel?.close()
            activeInputChannel = nil
            stdinResponse = ""
            interactivePromptState = InteractivePromptState()
            runningProcess = nil

            if isAttemptCancelled(attemptID) {
                finishCancelledAttempt(attemptID: attemptID, plugin: plugin, allocatedPath: profile.path)
                return
            }

            guard loginResult.exitCode == 0 else {
                let cleanupError = gate.cleanupFailedDirectory(at: profile.path, for: plugin.pluginID)
                if phase == .loggingIn {
                    phase = .failed
                    if let cleanupError {
                        // Do not allow any retry until the failed attempt's directory
                        // has been cleaned up cleanly.
                        antigravityFallbackOffer = .none
                        errorMessage = "\(plugin.displayName) login failed (exit code \(loginResult.exitCode)), and CtrlX could not clean up the temporary directory at \(profile.path) (\(cleanupError)). Remove it manually before retrying."
                    } else {
                        let diagnosis = Self.diagnoseLoginFailure(
                            plugin: plugin,
                            exitCode: loginResult.exitCode,
                            output: loginResult.output,
                            usedLegacyConsumerLogin: useAntigravityLegacyConsumerLogin
                        )
                        errorMessage = diagnosis.errorMessage
                        antigravityFallbackOffer = diagnosis.antigravityFallbackOffer
                    }
                }
                return
            }

            phase = .verifying
            let profilePath = profile.path
            let defaultRootPath = plugin.defaultHomeDirectory().path
            let probe = await Task.detached(priority: .userInitiated) {
                Self.probeIdentity(
                    plugin: plugin,
                    command: cliCommand,
                    configRoot: profilePath,
                    isDefault: false,
                    effectivePath: effectivePath
                )
            }.value
            if isAttemptCancelled(attemptID) {
                finishCancelledAttempt(attemptID: attemptID, plugin: plugin, allocatedPath: profile.path)
                return
            }
            guard probe.loggedIn else {
                let cleanupError = gate.cleanupFailedDirectory(at: profile.path, for: plugin.pluginID)
                phase = .failed
                antigravityFallbackOffer = .none
                if let cleanupError {
                    errorMessage = "Could not verify an active \(plugin.displayName) sign-in in \(profile.path), and cleanup failed (\(cleanupError)). Remove that directory manually before retrying."
                } else {
                    errorMessage = "Could not verify an active \(plugin.displayName) sign-in in \(profile.path). Complete login in the browser and try again."
                }
                return
            }

            let defaultProbe = await Task.detached(priority: .userInitiated) {
                Self.probeIdentity(
                    plugin: plugin,
                    command: cliCommand,
                    configRoot: defaultRootPath,
                    isDefault: true,
                    effectivePath: effectivePath
                )
            }.value
            if isAttemptCancelled(attemptID) {
                finishCancelledAttempt(attemptID: attemptID, plugin: plugin, allocatedPath: profile.path)
                return
            }

            profile.accountHint = probe.hint
            profile.accountIdentityKey = probe.identityKey
            profile.lastVerifiedAt = probe.identityKey != nil ? Date() : nil

            do {
                try await coordinator.registerManagedAccount(profile, defaultIdentityKey: defaultProbe.identityKey)
                registeredProfile = profile
            } catch {
                let cleanupError = gate.cleanupFailedDirectory(at: profile.path, for: plugin.pluginID)
                guard !isSheetDismissed else { return }
                phase = .failed
                antigravityFallbackOffer = .none
                if let cleanupError {
                    errorMessage = "\(error.localizedDescription) Additionally, CtrlX could not clean up the temporary directory at \(profile.path) (\(cleanupError)). Remove it manually before retrying."
                } else {
                    errorMessage = error.localizedDescription
                }
                return
            }
            guard !isSheetDismissed else { return }

            if probe.identityKey == nil {
                identityUnverifiedWarning = "Account identity could not be verified from CLI metadata; duplicate-account detection was skipped."
            }

            // Auto-install CtrlX Plugin Hook into the newly isolated directory and surface failures honestly.
            let hookError = await coordinator.installPlugin(id: plugin.pluginID, configRoot: profile.path)
            phase = .succeeded
            let emailPart = probe.hint.map { " (\($0))" } ?? ""
            if let hookError {
                addedSummary = "Added '\(profile.alias)'\(emailPart) as \(profile.providerID)."
                hookInstallWarning = "CtrlX hooks could not be installed automatically: \(hookError)"
            } else {
                addedSummary = "Added '\(profile.alias)'\(emailPart) as \(profile.providerID). CtrlX hooks installed and quota refresh started."
            }
            onAdded()
        }

        private func retryHookInstall() async {
            guard !isRetryingHookInstall, let profile = registeredProfile else { return }
            isRetryingHookInstall = true
            defer { isRetryingHookInstall = false }
            if let hookError = await coordinator.installPlugin(id: profile.pluginID, configRoot: profile.path) {
                hookInstallWarning = "CtrlX hooks could not be installed: \(hookError)"
            } else {
                hookInstallWarning = nil
                let emailPart = profile.accountHint.map { " (\($0))" } ?? ""
                addedSummary = "Added '\(profile.alias)'\(emailPart) as \(profile.providerID). CtrlX hooks installed and quota refresh started."
            }
        }

        struct LoginProcessResult: Sendable, Equatable {
            let exitCode: Int32
            let output: String
        }

        enum AntigravityFallbackOffer: Sendable, Equatable {
            case none
            /// High-confidence Unified Login plan/organization lookup failure:
            /// promote Standard Google Login as the primary action.
            case primary
            /// Other non-cancelled Unified Login CLI failure: keep Retry primary
            /// and expose Standard Google Login as a secondary escape hatch.
            case secondary
        }

        struct LoginFailureDiagnosis: Sendable, Equatable {
            let errorMessage: String
            let antigravityFallbackOffer: AntigravityFallbackOffer

            var offerAntigravityFreeLogin: Bool {
                antigravityFallbackOffer == .primary
            }
        }

        struct AliasEditOutcome: Sendable, Equatable {
            let fallbackOffer: AntigravityFallbackOffer
            let errorMessage: String?
        }

        nonisolated static func stateAfterAliasEdit(
            currentOffer: AntigravityFallbackOffer,
            currentErrorMessage: String?,
            blockedCleanupDirectoryPath: String?
        ) -> AliasEditOutcome {
            guard blockedCleanupDirectoryPath == nil else {
                return AliasEditOutcome(fallbackOffer: .none, errorMessage: currentErrorMessage)
            }
            if currentOffer != .none {
                return AliasEditOutcome(fallbackOffer: .none, errorMessage: nil)
            }
            return AliasEditOutcome(fallbackOffer: .none, errorMessage: currentErrorMessage)
        }

        @MainActor
        static func terminateProcess(
            _ process: Process,
            sigkillGrace: Duration = .seconds(2)
        ) -> Task<Void, Never> {
            if process.isRunning {
                process.terminate()
            }
            return Task { @MainActor in
                try? await Task.sleep(for: sigkillGrace)
                guard !Task.isCancelled, process.isRunning else { return }
                let pid = process.processIdentifier
                if pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }

        nonisolated static func shouldUseLegacyConsumerLoginOnAliasSubmit(
            offer: AntigravityFallbackOffer
        ) -> Bool {
            offer == .primary
        }

        nonisolated static func cleanupFailedLoginDirectory(
            at path: String,
            removeItem: (String) throws -> Void = { try FileManager.default.removeItem(atPath: $0) }
        ) -> String? {
            do {
                try removeItem(path)
                return nil
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
                    return nil
                }
                if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
                    return nil
                }
                return error.localizedDescription
            }
        }

        /// Tracks CLI interactive prompt readiness and safe log formatting so
        /// sensitive auth/verification codes are never echoed into `outputLog`
        /// (`R02`) and submitted prompts hide immediately until the CLI emits a
        /// new interactive prompt (`R03`).
        struct InteractivePromptState: Sendable, Equatable {
            var cliOutputRevision = 0
            var respondedAtCLIOutputRevision: Int?

            mutating func recordCLIOutputChunk(_ chunk: String) {
                if chunk.contains(where: { !$0.isWhitespace }) {
                    cliOutputRevision += 1
                }
            }

            func activePromptKind(for outputLog: String) -> AntigravityAccountProbe.LoginInteractivePromptKind? {
                guard respondedAtCLIOutputRevision != cliOutputRevision else { return nil }
                return AntigravityAccountProbe.loginInteractivePromptKind(in: outputLog)
            }

            mutating func recordSubmission(
                input: String,
                promptKind: AntigravityAccountProbe.LoginInteractivePromptKind,
                currentOutputLog: String
            ) -> String {
                respondedAtCLIOutputRevision = cliOutputRevision
                let leadingNewline = currentOutputLog.isEmpty || currentOutputLog.hasSuffix("\n") ? "" : "\n"
                switch promptKind {
                case .selection:
                    return "\(leadingNewline)> \(input)\n"
                case .sensitiveCode:
                    return "\(leadingNewline)[response sent]\n"
                }
            }
        }

        /// Thread-safe, `SIGPIPE`-safe, single-close stdin writer for interactive
        /// CLI login prompts (such as `agy`'s multi-plan selection).
        final class LoginInputChannel: @unchecked Sendable {
            private let lock = NSLock()
            private let handle: FileHandle
            private var isClosed = false

            init(pipe: Pipe) {
                self.handle = pipe.fileHandleForWriting
                _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
            }

            @discardableResult
            func sendLine(_ text: String) -> Bool {
                lock.withLock {
                    guard !isClosed else { return false }
                    do {
                        try handle.write(contentsOf: Data((text + "\n").utf8))
                        return true
                    } catch {
                        return false
                    }
                }
            }

            func close() {
                lock.withLock {
                    guard !isClosed else { return }
                    isClosed = true
                    try? handle.close()
                }
            }

            deinit {
                close()
            }
        }

        nonisolated static func prepareLoginEnvironment(
            plugin: ManagedAccountPlugin,
            configDirectoryPath: String,
            effectivePath: String,
            baseEnvironment: [String: String],
            useAntigravityLegacyConsumerLogin: Bool = false
        ) -> [String: String] {
            var env = baseEnvironment
            env["PATH"] = effectivePath
            plugin.applySubscriptionEnvironment(
                to: &env,
                configDirectoryPath: configDirectoryPath,
                usesDefaultDirectory: false
            )
            if plugin == .antigravity {
                if useAntigravityLegacyConsumerLogin {
                    env[ManagedAccountPlugin.antigravityUnifiedLoginKey] = "0"
                } else {
                    env.removeValue(forKey: ManagedAccountPlugin.antigravityUnifiedLoginKey)
                }
            }
            return env
        }

        nonisolated static func diagnoseLoginFailure(
            plugin: ManagedAccountPlugin,
            exitCode: Int32,
            output: String,
            usedLegacyConsumerLogin: Bool
        ) -> LoginFailureDiagnosis {
            let summary = AntigravityAccountProbe.extractLoginFailureSummary(from: output)
            if plugin == .antigravity, !usedLegacyConsumerLogin {
                // Cancellation, signal termination, and launch failure never offer Standard Google Login fallback.
                if exitCode == 126 || exitCode == 127 || exitCode >= 128
                    || AntigravityAccountProbe.loginOutputIndicatesCancellation(output) {
                    if let summary, !summary.isEmpty {
                        return LoginFailureDiagnosis(
                            errorMessage: "\(plugin.displayName) login failed (exit code \(exitCode)): \(summary)",
                            antigravityFallbackOffer: .none
                        )
                    }
                    return LoginFailureDiagnosis(
                        errorMessage: "\(plugin.displayName) login exited with code \(exitCode). Inspect the log above and try again.",
                        antigravityFallbackOffer: .none
                    )
                }
                if AntigravityAccountProbe.loginOutputIndicatesUnifiedPlanFailure(output) {
                    let detail = summary ?? "no plan found for this account"
                    return LoginFailureDiagnosis(
                        errorMessage: "Antigravity unified login could not load a paid or Workspace plan for this Google account (\(detail)). Click \"Continue with Standard Google Login\" below to sign in without a paid plan.",
                        antigravityFallbackOffer: .primary
                    )
                }
                let detailMessage: String = if let summary, !summary.isEmpty {
                    "\(plugin.displayName) login failed (exit code \(exitCode)): \(summary). Click \"Retry\", or click \"Try Standard Google Login\" if this account has no paid plan."
                } else {
                    "\(plugin.displayName) login exited with code \(exitCode). Click \"Retry\", or click \"Try Standard Google Login\" if this account has no paid plan."
                }
                return LoginFailureDiagnosis(
                    errorMessage: detailMessage,
                    antigravityFallbackOffer: .secondary
                )
            }
            if let summary, !summary.isEmpty {
                return LoginFailureDiagnosis(
                    errorMessage: "\(plugin.displayName) login failed (exit code \(exitCode)): \(summary)",
                    antigravityFallbackOffer: .none
                )
            }
            return LoginFailureDiagnosis(
                errorMessage: "\(plugin.displayName) login exited with code \(exitCode). Inspect the log above and try again.",
                antigravityFallbackOffer: .none
            )
        }

        nonisolated static func runLoginProcess(
            command: String,
            arguments: [String],
            environment: [String: String],
            onProcessStarted: (@Sendable (Process, LoginInputChannel) async -> Void)? = nil,
            onOutputChunk: (@Sendable (String) async -> Void)? = nil
        ) async -> LoginProcessResult {
            let process = Process()
            if command.hasPrefix("/") {
                process.executableURL = URL(fileURLWithPath: command)
                process.arguments = arguments
            } else {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = [command] + arguments
            }
            process.environment = environment

            let outputPipe = Pipe()
            let inputPipe = Pipe()
            let inputChannel = LoginInputChannel(pipe: inputPipe)
            process.standardOutput = outputPipe
            process.standardError = outputPipe
            process.standardInput = inputPipe

            let (outputStream, outputContinuation) = AsyncStream<Data>.makeStream()
            outputPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    outputContinuation.finish()
                } else {
                    outputContinuation.yield(data)
                }
            }

            let drainTask = Task { () -> Data in
                var accumulated = Data()
                for await data in outputStream {
                    accumulated.append(data)
                    // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
                    let chunk = String(decoding: data, as: UTF8.self)
                    await onOutputChunk?(chunk)
                }
                return accumulated
            }

            let (exitStream, exitContinuation) = AsyncStream<Int32>.makeStream()
            process.terminationHandler = { finished in
                let status: Int32 = finished.terminationReason == .uncaughtSignal
                    ? 128 + finished.terminationStatus
                    : finished.terminationStatus
                exitContinuation.yield(status)
                exitContinuation.finish()
            }

            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                exitContinuation.finish()
                outputPipe.fileHandleForReading.readabilityHandler = nil
                outputContinuation.finish()
                inputChannel.close()
                _ = await drainTask.value
                let message = "\nFailed to launch \(command): \(error.localizedDescription)\n"
                await onOutputChunk?(message)
                return LoginProcessResult(exitCode: 127, output: message)
            }

            await onProcessStarted?(process, inputChannel)

            var exitCode: Int32 = 1
            for await status in exitStream {
                exitCode = status
            }

            // Allow readabilityHandler to deliver trailing pipe bytes and natural EOF
            // before returning, capped so an inherited grandchild fd cannot stall exit.
            let eofGuard = Task {
                do {
                    try await Task.sleep(for: .milliseconds(1_500))
                    outputPipe.fileHandleForReading.readabilityHandler = nil
                    outputContinuation.finish()
                } catch {
                    return
                }
            }
            let rawOutput = await drainTask.value
            eofGuard.cancel()
            inputChannel.close()

            // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
            return LoginProcessResult(exitCode: exitCode, output: String(decoding: rawOutput, as: UTF8.self))
        }

        struct IdentityProbe: Sendable, Equatable {
            let loggedIn: Bool
            let hint: String?
            let identityKey: String?
        }

        nonisolated static func probeIdentity(
            plugin: ManagedAccountPlugin,
            command: String,
            configRoot: String,
            isDefault: Bool,
            effectivePath: String? = nil
        ) -> IdentityProbe {
            var env = ProcessInfo.processInfo.environment
            if let effectivePath, !effectivePath.isEmpty {
                env["PATH"] = effectivePath
            }
            plugin.applySubscriptionEnvironment(
                to: &env,
                configDirectoryPath: configRoot,
                usesDefaultDirectory: isDefault
            )
            switch plugin {
            case .codex:
                if let fileIdentity = CodexAppServerProbe.readAuthJSONIdentity(configRoot: configRoot) {
                    return IdentityProbe(
                        loggedIn: fileIdentity.loggedIn,
                        hint: fileIdentity.hint,
                        identityKey: fileIdentity.identityKey
                    )
                }
                // Keyring mode (no auth.json): query `codex app-server --stdio`
                // sequentially with stdin kept open for verified workspace + email identity.
                if let live = CodexAppServerProbe.probe(
                    command: command,
                    environment: env,
                    includeQuotas: false,
                    hasFileIdentity: false,
                    clientName: "ctrlx_gui",
                    timeout: 15
                ) {
                    return IdentityProbe(
                        loggedIn: live.loggedIn,
                        hint: live.hint,
                        identityKey: live.identityKey
                    )
                }
                // Fallback: `codex login status` verifies sign-in state without producing a false positive.
                let proc = Process()
                if command.hasPrefix("/") {
                    proc.executableURL = URL(fileURLWithPath: command)
                    proc.arguments = ["login", "status"]
                } else {
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    proc.arguments = [command, "login", "status"]
                }
                proc.environment = env
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                proc.standardInput = FileHandle.nullDevice
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
                    let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
                    let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    let combined = (stderr + "\n" + stdout).trimmingCharacters(in: .whitespacesAndNewlines)
                    let loggedIn = proc.terminationStatus == 0 && combined.localizedCaseInsensitiveContains("logged in")
                    return IdentityProbe(
                        loggedIn: loggedIn,
                        hint: loggedIn ? combined.split(separator: "\n").first.map(String.init) : nil,
                        identityKey: nil
                    )
                } catch {
                    return IdentityProbe(loggedIn: false, hint: nil, identityKey: nil)
                }

            case .claudeCode:
                let proc = Process()
                if command.hasPrefix("/") {
                    proc.executableURL = URL(fileURLWithPath: command)
                    proc.arguments = ["auth", "status"]
                } else {
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    proc.arguments = [command, "auth", "status"]
                }
                proc.environment = env
                let out = Pipe()
                proc.standardOutput = out
                proc.standardError = FileHandle.nullDevice
                proc.standardInput = FileHandle.nullDevice
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let data = out.fileHandleForReading.readDataToEndOfFile()
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        let loggedIn = json["loggedIn"] as? Bool ?? false
                        let email = json["email"] as? String
                        let orgID = json["orgId"] as? String
                        let key: String? = if loggedIn, let email, !email.isEmpty {
                            "anthropic:\(orgID ?? ""):\(email.lowercased())"
                        } else {
                            nil
                        }
                        return IdentityProbe(loggedIn: loggedIn, hint: email, identityKey: key)
                    }
                } catch {
                    return IdentityProbe(loggedIn: false, hint: nil, identityKey: nil)
                }
                return IdentityProbe(loggedIn: false, hint: nil, identityKey: nil)

            case .antigravity:
                let probed = AntigravityAccountProbe.probe(
                    command: command,
                    configRoot: configRoot,
                    isDefault: isDefault,
                    includeQuotas: false,
                    baseEnvironment: env,
                    timeout: 15
                )
                return IdentityProbe(
                    loggedIn: probed.loggedIn,
                    hint: probed.hint,
                    identityKey: probed.identityKey
                )
            }
        }
    }
#endif

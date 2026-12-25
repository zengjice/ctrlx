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
        @State private var allocatedPath: String?

        private enum Phase: Equatable {
            case ready
            case loggingIn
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
                            .onSubmit {
                                if canStart {
                                    Task { await startLogin() }
                                }
                            }
                            .accessibilityIdentifier("managedAccountAliasField")
                    }
                }

                if !outputLog.isEmpty || phase == .loggingIn || phase == .verifying {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            if phase == .loggingIn || phase == .verifying {
                                ProgressView().controlSize(.small)
                            }
                            Text(statusHeading)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        ScrollView {
                            Text(outputLog.isEmpty ? "Waiting for CLI output…" : outputLog)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                        .frame(height: 150)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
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
                            cancelLogin()
                        }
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
                        Button("Start Login") {
                            Task { await startLogin() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canStart)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("managedAccountStartLogin")
                    }
                }
            }
            .padding(20)
            .frame(width: 480)
            .onDisappear {
                if phase == .loggingIn {
                    cancelLogin()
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
            case .verifying: "Verifying account, checking duplicates, and installing CtrlX hooks…"
            case .succeeded: "Account ready"
            case .failed: "Login did not complete"
            }
        }

        private func cancelLogin() {
            if let proc = runningProcess, proc.isRunning {
                proc.terminate()
            }
            runningProcess = nil
            if let allocatedPath {
                try? FileManager.default.removeItem(atPath: allocatedPath)
                self.allocatedPath = nil
            }
            phase = .failed
            errorMessage = "Sign-in was cancelled."
        }

        private func startLogin() async {
            guard let plugin else { return }
            let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedAlias.isEmpty else { return }

            errorMessage = nil
            addedSummary = nil
            hookInstallWarning = nil
            identityUnverifiedWarning = nil
            registeredProfile = nil
            outputLog = ""
            phase = .loggingIn

            let cliCommand = commandPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? plugin.defaultCommand
                : commandPath
            var env = ProcessInfo.processInfo.environment
            let effectivePath = ProcessRunner.effectivePath(
                resolved: loginShellPath.resolve(),
                inherited: env["PATH"]
            )
            env["PATH"] = effectivePath

            if plugin == .antigravity {
                let verificationEnv = env
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try AntigravityAccountProbe.verifyManagedIsolation(
                            executable: cliCommand,
                            environment: verificationEnv
                        )
                    }.value
                } catch {
                    phase = .failed
                    errorMessage = error.localizedDescription
                    return
                }
            }

            let registry = AccountRegistry()
            var profile: ManagedAccountProfile
            do {
                profile = try registry.allocateAccount(pluginID: plugin.pluginID, alias: trimmedAlias)
                allocatedPath = profile.path
            } catch {
                phase = .failed
                errorMessage = error.localizedDescription
                return
            }

            plugin.applySubscriptionEnvironment(
                to: &env,
                configDirectoryPath: profile.path,
                usesDefaultDirectory: false
            )
            let loginArguments = plugin.managedDirectoryPrefixArguments(configDirectoryPath: profile.path)
                + plugin.loginArguments

            let exitCode = await runStreamingLogin(command: cliCommand, arguments: loginArguments, environment: env)
            runningProcess = nil

            guard exitCode == 0 else {
                try? FileManager.default.removeItem(atPath: profile.path)
                allocatedPath = nil
                if phase == .loggingIn {
                    phase = .failed
                    errorMessage = "\(plugin.displayName) login exited with code \(exitCode). Inspect the log above and try again."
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
            guard probe.loggedIn else {
                try? FileManager.default.removeItem(atPath: profile.path)
                allocatedPath = nil
                phase = .failed
                errorMessage = "Could not verify an active \(plugin.displayName) sign-in in \(profile.path). Complete login in the browser and try again."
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

            profile.accountHint = probe.hint
            profile.accountIdentityKey = probe.identityKey
            profile.lastVerifiedAt = probe.identityKey != nil ? Date() : nil

            do {
                try await coordinator.registerManagedAccount(profile, defaultIdentityKey: defaultProbe.identityKey)
                allocatedPath = nil
                registeredProfile = profile
            } catch {
                try? FileManager.default.removeItem(atPath: profile.path)
                allocatedPath = nil
                phase = .failed
                errorMessage = error.localizedDescription
                return
            }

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

        private func runStreamingLogin(
            command: String,
            arguments: [String],
            environment: [String: String]
        ) async -> Int32 {
            let process = Process()
            if command.hasPrefix("/") {
                process.executableURL = URL(fileURLWithPath: command)
                process.arguments = arguments
            } else {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = [command] + arguments
            }
            process.environment = environment
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
                let chunk = String(decoding: data, as: UTF8.self)
                Task { @MainActor in
                    outputLog += chunk
                }
            }

            do {
                runningProcess = process
                try process.run()
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                outputLog += "\nFailed to launch \(command): \(error.localizedDescription)\n"
                return 127
            }

            return await withCheckedContinuation { continuation in
                process.terminationHandler = { finished in
                    pipe.fileHandleForReading.readabilityHandler = nil
                    let remaining = pipe.fileHandleForReading.readDataToEndOfFile()
                    if !remaining.isEmpty {
                        // swiftlint:disable:next optional_data_string_conversion - Preserve readable process output when some bytes are invalid UTF-8.
                        let tail = String(decoding: remaining, as: UTF8.self)
                        Task { @MainActor in
                            outputLog += tail
                        }
                    }
                    continuation.resume(returning: finished.terminationStatus)
                }
            }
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

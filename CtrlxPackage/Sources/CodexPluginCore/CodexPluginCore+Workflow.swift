import CtrlxNetworking
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension CodexPluginCore: AgentNativeControlIdentityProviding {
    public nonisolated func nativeControlIdentity(
        paneID _: String,
        processID: Int32,
        runtimeID: String
    ) -> AgentNativeControlIdentity? {
        guard distribution == .codex else { return nil }
        @Dependency(CodexNativeChatClient.self) var nativeChat
        guard let binding = nativeChat.bindingAtLaunch(processID, runtimeID) else { return nil }
        return AgentNativeControlIdentity(
            state: binding.identityState,
            supportsWorkingModelSwitch: binding.controlCapabilities?.supportsWorkingModelSwitch == true,
            supportsNativeRename: binding.controlCapabilities?.supportsNativeRename == true
        )
    }
}

extension CodexPluginCore: AgentWorkflowProviding, AgentSessionRenaming {
    public nonisolated var sessionRenameCommand: AgentSessionRenameCommand {
        .inline("/rename")
    }

    public func renameSessionNative(
        _ title: String,
        context: AgentSessionControlContext,
        beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<String> {
        guard distribution == .codex else {
            return .unsupported(reason: "Traex does not use Codex native app-server control.")
        }
        guard case let .verified(conversationID) = context.identityState else {
            return .notSent(reason: "The active Codex conversation could not be verified.", fallbackEligible: false)
        }
        guard let processID = Int32(context.processID) else {
            return .notSent(reason: "The Codex process identity could not be verified.", fallbackEligible: false)
        }
        @Dependency(CodexNativeChatClient.self) var nativeChat
        guard let binding = await nativeChat.binding(processID, context.runtimeID) else {
            return .notSent(reason: "Codex native control channel is unavailable.", fallbackEligible: true)
        }
        guard binding.controlCapabilities?.supportsNativeRename == true else {
            return .unsupported(reason: "This Codex CLI does not support native session renaming.")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-codex-rename-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try Data(title.utf8).write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            return .notSent(reason: "Could not prepare the rename title payload.", fallbackEligible: false)
        }
        let timeout = Self.timeoutSeconds(context.timeout, defaultSeconds: 7)
        return await nativeChat.rename(processID, context.runtimeID, conversationID, file, timeout, beforeWrite)
    }

    public nonisolated var workflowCLIVersionSupport: String? {
        distribution.automationVersionPolicy.supportedVersions
    }

    public nonisolated func supportsWorkflowCLI(_ version: String) -> Bool {
        distribution.automationVersionPolicy.supports(version)
    }

    public nonisolated var workflowComposer: AgentWorkflowComposer {
        .init(
            prompt: distribution == .codex ? "› " : "❯ ",
            dimPlaceholder: distribution == .codex ? "Ask Codex to do anything" : "Ask TRAE CLI to do anything",
            allowsAnyDimPlaceholder: distribution == .traex,
            pendingInputHints: ["Queued follow-up inputs"],
            startupBannerPrefix: distribution == .codex ? ">_ OpenAI Codex" : nil,
            startupHeaderBusyLine: distribution == .codex ? "loading" : nil,
            startupBodyBusyLines: distribution == .codex ? [
                "Resuming session…",
                "Resuming session...",
                "Forking session…",
                "Forking session...",
            ] : []
        )
    }

    public nonisolated var workflowCapabilities: AgentWorkflowCapabilities {
        .init(maximumInputBytes: 256 * 1_024, mediaTypes: ["image/png", "image/jpeg"])
    }

    public nonisolated func isSkippableStartupUpdate(_ lines: [String]) -> Bool {
        guard distribution == .codex else { return false }
        // Codex 0.160–0.175 update_prompt.rs: Escape selects NotNow, without
        // changing the saved dismissal version or selecting the default updater.
        let text = lines.map { line in
            let value = line.trimmingCharacters(in: .whitespaces)
            return value.hasPrefix("› ") ? String(value.dropFirst(2)) : value
        }.joined().filter { !$0.isWhitespace }
        return text.wholeMatch(of: /Updateavailable·[0-9]+\.[0-9]+\.[0-9]+→[0-9]+\.[0-9]+\.[0-9]+Releasenotes:https:\/\/github\.com\/openai\/codex\/releases\/latest1\.Updatenow\(runs`[^`]+`\)2\.Skip3\.Skipuntilnextversionentercontinue·escskip/) != nil
    }

    public nonisolated func workflowTranscript(conversationID: String, nativeTurnID: String, prompt: String, candidate: String) -> any AgentWorkflowTranscriptParser {
        CodexWorkflowTranscript(conversationID: conversationID, nativeTurnID: nativeTurnID, agentName: distribution.displayName)
    }
}

extension CodexPluginCore: AgentStartupFolderTrustProviding {
    private static let folderTrustWarning =
        "Trust this folder? Codex can read, edit, and run files here, subject to your permission settings. Folder settings can run code automatically, even without a model request. Continue only if you trust these files. Your trust decision will be saved."
    private static let folderTrustFooters: Set = [
        "2. Back to Agent Command Center enter continue · esc back · ^c quit",
        "2. Back to Agent Command Center enter continue · esc back · ⌃c quit",
    ]

    public nonisolated func promptAction(in lines: [String], directory: String) -> AgentPromptAction? {
        if isSkippableStartupUpdate(lines) {
            return .skipUpdate
        }
        if distribution == .codex, Self.isStartupHookReview(lines: lines) {
            return .skipHookReview
        }
        if isStartupFolderTrust(lines, directory: directory) {
            return .trustFolder
        }
        return nil
    }

    public nonisolated func isStartupFolderTrust(_ lines: [String], directory: String) -> Bool {
        guard distribution == .codex, directory.hasPrefix("/"), !directory.utf8.contains(0) else { return false }
        // Unlike an update, Enter persists a decision. Keep the path and selection
        // exact, allowing the path and warning to wrap across narrow panes.
        let rows = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard
            rows.count >= 6, rows[0] == "Folder access",
            let selection = rows.firstIndex(of: "› 1. Trust and continue"),
            rows.indices.filter({ rows[$0] == "› 1. Trust and continue" }).count == 1,
            selection > 2 else { return false }
        var warningStart: Int?
        for start in stride(from: selection - 1, through: 2, by: -1) {
            let joined = rows[start..<selection].joined(separator: " ")
            if joined.count > Self.folderTrustWarning.count {
                break
            }
            if joined == Self.folderTrustWarning {
                warningStart = start
                break
            }
        }
        guard let warningStart else { return false }
        let pathLines = Array(rows[1..<warningStart])
        guard AgentFolderTrustPath.matchesWrappedDirectory(pathLines, expected: directory) else { return false }
        return Self.folderTrustFooters.contains(rows[(selection + 1)...].joined(separator: " "))
    }

    public nonisolated func isFolderTrustResume(_ invocation: AgentResumeInvocation, conversationID: String, directory: String) -> Bool {
        // The Host removes only a verified local native Chat socket from argv.
        guard
            distribution == .codex, UUID(uuidString: conversationID) != nil,
            invocation.arguments.count >= 4,
            invocation.arguments[0] == "resume",
            invocation.arguments[1] == conversationID,
            invocation.arguments[2] == "-C",
            AgentFolderTrustPath.matches(invocation.arguments[3], directory) else { return false }
        return Self.validatesCodexFolderTrustOptions(Array(invocation.arguments.dropFirst(4)), directory: directory, allowsDirectoryOption: false)
    }

    public nonisolated func isFolderTrustLaunch(_ invocation: AgentResumeInvocation, mode: AgentFolderTrustLaunchMode, directory: String) -> Bool {
        guard distribution == .codex, directory.hasPrefix("/"), !directory.utf8.contains(0) else { return false }
        switch mode {
        case let .resume(conversationID):
            return isFolderTrustResume(invocation, conversationID: conversationID, directory: directory)
        case let .fork(conversationID):
            guard
                UUID(uuidString: conversationID) != nil,
                invocation.arguments.count >= 4,
                invocation.arguments[0] == "fork",
                invocation.arguments[1] == conversationID,
                invocation.arguments[2] == "-C",
                AgentFolderTrustPath.matches(invocation.arguments[3], directory) else { return false }
            return Self.validatesCodexFolderTrustOptions(Array(invocation.arguments.dropFirst(4)), directory: directory, allowsDirectoryOption: false)
        case .fresh:
            return Self.validatesCodexFolderTrustOptions(invocation.arguments, directory: directory, allowsDirectoryOption: true)
        }
    }

    /// Returns true when raw Codex CLI arguments belong to a non-interactive
    /// startup probe or helper subprocess (such as `native_chat.py`'s `--help`,
    /// `app-server --help`, `app-server generate-json-schema`, or
    /// `app-server --listen` child) rather than the interactive TUI.
    public nonisolated static func isNonInteractiveHelperArguments(_ arguments: [String]) -> Bool {
        let valueOptions: Set = [
            "-c", "--config", "-m", "--model", "-p", "--profile",
            "-s", "--sandbox", "-a", "--ask-for-approval",
            "-C", "--cd", "-i", "--image",
            "--add-dir", "--local-provider", "--enable", "--disable",
            "--remote", "--shell-tool-timeout",
        ]
        var index = 0
        while index < arguments.count {
            let raw = arguments[index]
            index += 1
            if raw == "--" {
                return false
            }
            if raw == "--help" || raw == "-h" || raw == "--version" || raw == "-V" {
                return true
            }
            if raw.hasPrefix("-") {
                let key = String(raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[0])
                if !raw.contains("="), valueOptions.contains(key), index < arguments.count {
                    index += 1
                }
                continue
            }
            return raw == "app-server"
        }
        return false
    }

    /// Strict raw-argv option validator for Codex fresh/fork/resume launches.
    /// Rejects `--remote`, `--cloud`, unknown flags, `--`, and any unexpected positional
    /// subcommand or prompt. Allows actual provider/telemetry `-c` overrides and known flags.
    private nonisolated static func validatesCodexFolderTrustOptions(
        _ arguments: [String],
        directory: String,
        allowsDirectoryOption: Bool
    ) -> Bool {
        let aliases: [String: String] = [
            "-c": "--config",
            "-m": "--model",
            "-p": "--profile",
            "-s": "--sandbox",
            "-a": "--ask-for-approval",
            "-C": "--cd",
            "-i": "--image",
        ]
        let valueOptions: Set = [
            "--config", "--model", "--profile", "--sandbox", "--ask-for-approval",
            "--add-dir", "--local-provider", "--image", "--enable", "--disable",
        ]
        let flagOptions: Set = [
            "--oss", "--search", "--no-alt-screen", "--no-daemon", "--strict-config",
            "--dangerously-bypass-approvals-and-sandbox", "--approve-for-me",
            "--dangerously-bypass-hook-trust", "--full-auto", "--yolo",
        ]
        var index = 0
        while index < arguments.count {
            let raw = arguments[index]
            index += 1
            guard raw != "--", raw.hasPrefix("-"), raw != "-" else { return false }
            let parts = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = aliases[String(parts[0])] ?? String(parts[0])
            let inline = parts.count == 2 ? String(parts[1]) : nil

            func takeValue() -> String? {
                if let inline {
                    return inline.isEmpty || inline.hasPrefix("-") ? nil : inline
                }
                guard index < arguments.count else { return nil }
                let next = arguments[index]
                // Never allow a missing separated value to swallow the next option flag (e.g. `--model --remote=...`).
                guard !next.isEmpty, !next.hasPrefix("-") else { return nil }
                index += 1
                return next
            }

            if key == "--cd" {
                guard allowsDirectoryOption, let value = takeValue(), AgentFolderTrustPath.matches(value, directory) else { return false }
            } else if key == "--config" {
                guard let value = takeValue(), value.contains("=") else { return false }
            } else if valueOptions.contains(key) {
                guard let value = takeValue(), !value.isEmpty else { return false }
            } else if flagOptions.contains(key) {
                guard inline == nil else { return false }
            } else {
                // Rejects --remote, --cloud, short combined options like -C/other, and unknown flags.
                return false
            }
        }
        return true
    }
}

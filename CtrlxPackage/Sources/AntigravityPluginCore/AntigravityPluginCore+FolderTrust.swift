import CtrlxPluginProtocol
import Foundation

extension AntigravityPluginCore: AgentStartupFolderTrustProviding {
    private static let folderTrustQuestion = "Do you trust the contents of this project?"
    private static let folderTrustBody = "Antigravity CLI requires permission to read, edit, and execute files here."
    private static let folderTrustSelectedOption = "> Yes, I trust this folder"
    private static let folderTrustRejectOption = "No, exit"
    private static let folderTrustFooter = "↑/↓ Navigate · enter Confirm"

    /// Recognizes Antigravity CLI's complete folder-trust menu with `Yes, I trust this folder`
    /// already selected. Accepts both the 1.6.x header (`Accessing workspace:` + exact wrapped
    /// directory) and headerless layouts, plus an optional right-aligned single-line model status bar.
    public nonisolated func isStartupFolderTrust(_ lines: [String], directory: String) -> Bool {
        guard directory.hasPrefix("/"), !directory.utf8.contains(0) else { return false }
        let nonEmpty = lines.compactMap { raw -> (raw: String, trimmed: String)? in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : (raw, trimmed)
        }
        guard
            let selected = nonEmpty.firstIndex(where: { $0.trimmed == Self.folderTrustSelectedOption }),
            nonEmpty.indices.filter({ nonEmpty[$0].trimmed == Self.folderTrustSelectedOption }).count == 1,
            !nonEmpty.contains(where: { $0.trimmed == "> \(Self.folderTrustRejectOption)" }),
            selected + 2 < nonEmpty.count,
            nonEmpty[selected + 1].trimmed == Self.folderTrustRejectOption else { return false }

        // Match wrapped footer hint (`↑/↓ Navigate · enter Confirm`).
        var footerEnd: Int?
        var combinedFooter = ""
        for idx in (selected + 2)..<min(nonEmpty.count, selected + 6) {
            combinedFooter = combinedFooter.isEmpty ? nonEmpty[idx].trimmed : combinedFooter + " " + nonEmpty[idx].trimmed
            if combinedFooter == Self.folderTrustFooter {
                footerEnd = idx
                break
            }
            if !Self.folderTrustFooter.hasPrefix(combinedFooter) {
                break
            }
        }
        guard let footerEnd else { return false }

        // Before the selected option, find exact question + body (allowing word-boundary wrapping).
        guard let questionStart = Self.questionStartIndex(in: nonEmpty, before: selected) else { return false }

        // After the footer hint, allow either nothing or at most one right-aligned model status row.
        let trailingCount = nonEmpty.count - (footerEnd + 1)
        if trailingCount > 1 {
            return false
        }
        if trailingCount == 1 {
            let status = nonEmpty[footerEnd + 1]
            let menuRowWidth = nonEmpty[questionStart...footerEnd].map(\.raw.count).max() ?? 0
            guard Self.isRightAlignedModelStatus(raw: status.raw, trimmed: status.trimmed, minimumLineWidth: menuRowWidth) else { return false }
        }

        // Header above the question: either absent, or strictly `Accessing workspace:` + exact directory.
        if questionStart == 0 {
            return true
        }
        guard
            questionStart >= 2,
            nonEmpty[0].trimmed == "Accessing workspace:" else { return false }
        let pathLines = nonEmpty[1..<questionStart].map(\.trimmed)
        return Self.matchesWrappedDirectory(pathLines, expected: directory)
    }

    public nonisolated func isFolderTrustResume(_ invocation: AgentResumeInvocation, conversationID: String, directory: String) -> Bool {
        isFolderTrustLaunch(invocation, mode: .resume(conversationID: conversationID), directory: directory)
    }

    public nonisolated func isFolderTrustLaunch(_ invocation: AgentResumeInvocation, mode: AgentFolderTrustLaunchMode, directory: String) -> Bool {
        Self.validatesFolderTrustLaunch(invocation, mode: mode, directory: directory)
    }

    /// Strict raw-argv validator (never uses `AgentResumeArguments.capture`, which skips positionals).
    /// Verifies standalone 1.6 (`--no-server` + final `--settings` `agentViewOnStart: false`) or
    /// process-bound 1.5 version proof, and enforces exact launch mode / expected conversation UUID.
    public nonisolated static func validatesFolderTrustLaunch(_ invocation: AgentResumeInvocation, mode: AgentFolderTrustLaunchMode, directory: String) -> Bool {
        guard
            directory.hasPrefix("/"), !directory.utf8.contains(0),
            invocation.configurationRoots["ANTIGRAVITY_APP_DATA_DIR"] == nil else { return false }
        if let processVersion = invocation.processVersion, supportedVersion(processVersion) == nil {
            return false
        }
        if let version = invocation.version, Self.supportedVersion(version) == nil {
            return false
        }

        let aliases: [String: String] = [
            "-r": "--conversation",
            "--resume": "--conversation",
            "-c": "--continue",
            "-p": "--print",
            "--prompt": "--print",
            "-i": "--prompt-interactive",
        ]
        let singleValueOptions: Set = ["--model", "--effort", "--mode", "--agent", "--project"]
        var seenSingleValues: Set<String> = []
        var hasNoServer = false
        var lastAgentViewDisabled = false
        var conversations: [String] = []
        var index = 0
        let arguments = invocation.arguments
        while index < arguments.count {
            let raw = arguments[index]
            index += 1
            // Reject `--` and any positional subcommand or prompt argument.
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
                // Never allow a missing separated value to swallow the next option flag (e.g. `--model --server`).
                guard !next.isEmpty, !next.hasPrefix("-") else { return nil }
                index += 1
                return next
            }

            if Self.resumeFlags.contains(key) {
                guard inline == nil else { return false }
                if key == "--no-server" {
                    hasNoServer = true
                }
            } else if key == "--conversation" {
                guard let value = takeValue(), !value.isEmpty else { return false }
                conversations.append(value)
            } else if Self.resumeValues.contains(key) {
                guard let value = takeValue(), !value.isEmpty else { return false }
                if singleValueOptions.contains(key) {
                    guard seenSingleValues.insert(key).inserted else { return false }
                }
                if key == "--project" {
                    guard AgentFolderTrustPath.matches(value, directory) else { return false }
                }
                if key == "--settings" {
                    guard let parsed = Self.safeInlineSettings(value) else { return false }
                    // Native --settings takes the last override; an earlier false does not survive a later override.
                    lastAgentViewDisabled = parsed["agentViewOnStart"] as? Bool == false
                }
            } else {
                // Strict allowlist: rejects --remote-agent, --hub, --server, --print, --continue, etc.
                return false
            }
        }

        switch mode {
        case .fresh:
            guard conversations.isEmpty else { return false }
        case let .fork(expectedID),
             let .resume(expectedID):
            guard UUID(uuidString: expectedID) != nil, conversations == [expectedID] else { return false }
        }

        // Only a process-bound 1.5 version qualifies for the legacy pre-AgentView exception.
        if Self.supportedVersion(invocation.processVersion ?? "")?.hasPrefix("1.5.") == true {
            return true
        }
        return hasNoServer && lastAgentViewDisabled
    }

    private nonisolated static func questionStartIndex(in rows: [(raw: String, trimmed: String)], before selected: Int) -> Int? {
        guard selected >= 2 else { return nil }
        for bodyStart in stride(from: selected - 1, through: 1, by: -1) {
            let body = rows[bodyStart..<selected].map(\.trimmed).joined(separator: " ")
            if body.count > folderTrustBody.count {
                break
            }
            guard body == folderTrustBody else { continue }
            for questionStart in stride(from: bodyStart - 1, through: 0, by: -1) {
                let question = rows[questionStart..<bodyStart].map(\.trimmed).joined(separator: " ")
                if question.count > folderTrustQuestion.count {
                    break
                }
                if question == folderTrustQuestion {
                    return questionStart
                }
            }
        }
        return nil
    }

    private nonisolated static func isRightAlignedModelStatus(raw: String, trimmed: String, minimumLineWidth: Int) -> Bool {
        let leadingSpaces = raw.prefix(while: { $0 == " " }).count
        guard
            leadingSpaces >= 4,
            raw.count + 4 >= minimumLineWidth,
            !trimmed.isEmpty,
            trimmed.count <= 64 else { return false }
        var segments = trimmed.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...3).contains(segments.count), segments.allSatisfy({ !$0.isEmpty }) else { return false }
        let knownModes: Set = ["auto", "plan", "accept-edits"]
        let knownEfforts: Set = ["minimal", "low", "medium", "high", "xhigh", "max"]
        if segments.count >= 2, knownModes.contains(segments[0].lowercased()) {
            segments.removeFirst()
        }
        var hasEffortSuffix = false
        if segments.count == 2, knownEfforts.contains(segments[1].lowercased()) {
            segments.removeLast()
            hasEffortSuffix = true
        }
        guard segments.count == 1 else { return false }
        return Self.isKnownModelDisplayName(segments[0], hasEffortSuffix: hasEffortSuffix)
    }

    /// Fail-closed allowlist for Antigravity model display names by family, version/tier/size,
    /// and qualifier so arbitrary Title-Case status or error text (e.g. `Gemini API Error`) stays manual.
    private nonisolated static func isKnownModelDisplayName(_ modelName: String, hasEffortSuffix: Bool) -> Bool {
        var tokens = modelName.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard (1...5).contains(tokens.count), tokens.allSatisfy({ !$0.isEmpty }) else { return false }

        let effortQualifiers: Set = ["(Minimal)", "(Low)", "(Medium)", "(High)", "(XHigh)", "(Max)"]
        let modeQualifiers: Set = ["(Thinking)", "(Preview)", "(Experimental)"]
        if let last = tokens.last, tokens.count >= 2 {
            if modeQualifiers.contains(last) {
                tokens.removeLast()
            } else if effortQualifiers.contains(last) {
                guard !hasEffortSuffix else { return false }
                tokens.removeLast()
            }
        }

        let isVersion: (String) -> Bool = { $0.wholeMatch(of: /^[0-9]+(?:\.[0-9]+)*$/) != nil }
        let isSize: (String) -> Bool = { $0.wholeMatch(of: /^[0-9]+(?:\.[0-9]+)*[BM]$/) != nil }
        let rest = Array(tokens.dropFirst())
        switch tokens[0] {
        case "Gemini":
            let tiers: Set = ["Neon", "Carbon", "Helium", "Hydrogen", "Argon", "Pro", "Flash", "Flash-Lite", "Ultra", "Nano"]
            switch rest.count {
            case 1:
                return tiers.contains(rest[0])
            case 2:
                return isVersion(rest[0]) && tiers.contains(rest[1])
            default:
                return false
            }
        case "Orchestrator":
            let codenames: Set = ["(Neon)", "(Carbon)", "(Helium)", "(Hydrogen)", "(Argon)"]
            return rest.count == 1 && codenames.contains(rest[0])
        case "Claude":
            let tiers: Set = ["Sonnet", "Opus", "Haiku"]
            switch rest.count {
            case 1:
                return tiers.contains(rest[0])
            case 2:
                return (tiers.contains(rest[0]) && isVersion(rest[1]))
                    || (isVersion(rest[0]) && tiers.contains(rest[1]))
            default:
                return false
            }
        case "Gemma":
            switch rest.count {
            case 1:
                return isVersion(rest[0])
            case 2:
                return isVersion(rest[0]) && isSize(rest[1])
            default:
                return false
            }
        case "GPT-OSS":
            return rest.count == 1 && isSize(rest[0])
        case let head where head.hasPrefix("GPT-"):
            guard head.wholeMatch(of: /^GPT-[0-9]+(?:\.[0-9]+)*[oa]?(?:-(?:Mini|Nano|Turbo|Pro|Codex))?$/) != nil else {
                return false
            }
            let subtiers: Set = ["Mini", "Nano", "Turbo", "Pro", "Codex"]
            switch rest.count {
            case 0:
                return true
            case 1:
                return !head.dropFirst(4).contains("-") && subtiers.contains(rest[0])
            default:
                return false
            }
        default:
            return false
        }
    }

    /// Reconstructs terminal-wrapped directory lines against `expected` without
    /// collapsing interior spaces. At each wrap boundary, accepts either a mid-token
    /// split (0 spaces) or a space-boundary wrap (1 space).
    private nonisolated static func matchesWrappedDirectory(_ pathLines: [String], expected: String) -> Bool {
        guard !pathLines.isEmpty, pathLines.count <= 16 else { return false }
        if pathLines.count == 1 {
            return AgentFolderTrustPath.matches(pathLines[0], expected)
        }
        let target = AgentFolderTrustPath.normalizeMacOSSystemAlias(expected)
        var lines = pathLines
        lines[0] = AgentFolderTrustPath.normalizeMacOSSystemAlias(lines[0])
        var remaining = target[...]
        for (offset, segment) in lines.enumerated() {
            if offset > 0 {
                if remaining.hasPrefix(segment) {
                    // Mid-token wrap (no space consumed).
                } else if remaining.first == " ", remaining.dropFirst().hasPrefix(segment) {
                    // Space-boundary wrap (single space consumed).
                    remaining = remaining.dropFirst()
                } else {
                    return false
                }
            } else {
                guard remaining.hasPrefix(segment) else { return false }
            }
            remaining = remaining.dropFirst(segment.count)
        }
        return remaining.isEmpty
    }
}

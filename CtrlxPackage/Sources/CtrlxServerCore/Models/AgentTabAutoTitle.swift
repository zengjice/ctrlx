import CodexPluginCore
import CtrlxPluginProtocol
import Foundation

/// Resolved initial tmux window title and ownership origin before explicit
/// user names, Worktree branch names, and system default launch names merge.
package struct InitialWindowTitle: Sendable, Equatable {
    package let name: String?
    package let origin: TmuxWindowTitleOrigin
}

/// Preserves why a tmux window received its initial title before explicit and
/// default names are merged at creation time (D2).
public enum TmuxWindowTitleOrigin: Sendable, Equatable {
    /// System-generated default name (e.g. `"codex"`, `"terminal 1"`).
    /// Eligible for automatic Agent session title sync.
    case automaticDefault
    /// System-generated or restored automatic title (e.g. Fork/Handoff default
    /// or resumed auto-titled archive). Writes `@ctrlx-auto-title` so sync
    /// continues following and external renames are detectable.
    case automaticFollowing
    /// User-entered, Worktree/branch, role, layout-explicit, or locked title.
    /// Writes `@ctrlx-manual-title 1` atomically during window creation.
    case explicitManual
}

/// Ownership classification of a tmux window's current title.
package enum WindowTitleOwnership: Sendable, Equatable {
    /// Explicitly locked via `@ctrlx-manual-title = 1`.
    case manualLocked
    /// Had `@ctrlx-auto-title`, but live `window_name != @ctrlx-auto-title`
    /// (including renames back to default names like `"codex"`).
    case externallyRenamed
    /// Pre-upgrade or unmanaged non-default custom title without CtrlX tags.
    case legacyCustomProtected
    /// Eligible for automatic session title updates.
    case autoEligible
}

/// Pure normalization, placeholder classification, and ownership rules for
/// automatic Agent session tab titles.
package enum AgentTabAutoTitle {
    package static let maxDisplayCharacters = 48
    package static let maxUTF8Bytes = 200

    private static let builtInPlaceholders: Set<String> = [
        "claude",
        "claude code",
        "claude-code",
        "codex",
        "traex",
        "traecli",
        "trae cli",
        "traex cli",
        "agy",
        "antigravity",
        "antigravity cli",
        "opencode",
        "pi",
        "omp",
        "oh-my-pi",
        "zsh",
        "bash",
        "fish",
        "sh",
        "nu",
        "pwsh",
        "csh",
        "tcsh",
        "ksh",
        "dash",
    ]

    /// Normalizes a native Agent session title into a safe single-line tab
    /// title bounded by `maxDisplayCharacters` and `maxUTF8Bytes`.
    package static func normalize(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        // Strip basic ANSI CSI escape sequences before removing control chars.
        let withoutANSI = raw.replacing(/\u{1B}\[[0-9;?]*[ -\/]*[@-~]/, with: "")

        var cleaned = String()
        cleaned.reserveCapacity(min(withoutANSI.count, maxUTF8Bytes))
        var pendingSpace = false
        for scalar in withoutANSI.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                pendingSpace = !cleaned.isEmpty
                continue
            }
            if scalar.properties.generalCategory == .control {
                continue
            }
            if pendingSpace {
                cleaned.append(" ")
                pendingSpace = false
            }
            cleaned.unicodeScalars.append(scalar)
        }
        guard !cleaned.isEmpty else { return nil }

        var truncated = false
        if cleaned.count > maxDisplayCharacters {
            cleaned = String(cleaned.prefix(maxDisplayCharacters - 1))
                .trimmingCharacters(in: .whitespaces)
            truncated = true
        }

        let ellipsis = "…"
        let ellipsisBytes = ellipsis.utf8.count
        var result = truncated ? cleaned + ellipsis : cleaned
        if result.utf8.count > maxUTF8Bytes {
            var base = cleaned
            while !base.isEmpty, base.utf8.count + ellipsisBytes > maxUTF8Bytes {
                base.removeLast()
            }
            base = base.trimmingCharacters(in: .whitespaces)
            guard !base.isEmpty else { return nil }
            result = base + ellipsis
        }

        result = result.trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? nil : result
    }

    /// Returns true if `title` is a CtrlX/shell/plugin default placeholder name.
    package static func isDefaultPlaceholderTitle(_ title: String, extraPluginNames: Set<String> = []) -> Bool {
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty {
            return true
        }
        if builtInPlaceholders.contains(normalized) {
            return true
        }
        if extraPluginNames.contains(normalized) {
            return true
        }
        return normalized.wholeMatch(of: /terminal [0-9]+/) != nil
    }

    /// Evaluates title ownership for a live tmux window (D1).
    package static func evaluateOwnership(
        windowName: String,
        hasManualTitle: Bool,
        autoTitle: String?,
        extraPluginNames: Set<String> = []
    ) -> WindowTitleOwnership {
        if hasManualTitle {
            return .manualLocked
        }
        if let autoTitle, !autoTitle.isEmpty {
            return windowName == autoTitle ? .autoEligible : .externallyRenamed
        }
        if isDefaultPlaceholderTitle(windowName, extraPluginNames: extraPluginNames) {
            return .autoEligible
        }
        return .legacyCustomProtected
    }

    /// Computes the Host-local `autoFollowTitle` boolean stored when archiving
    /// a tab (D6).
    package static func archivedAutoFollowTitle(
        for paneInfo: PaneInfo,
        extraPluginNames: Set<String> = []
    ) -> Bool {
        evaluateOwnership(
            windowName: paneInfo.windowName,
            hasManualTitle: paneInfo.hasManualTitle,
            autoTitle: paneInfo.autoTitle,
            extraPluginNames: extraPluginNames
        ) == .autoEligible
    }

    /// Resolves the tmux title origin when restoring (Resume or Fork) an
    /// archived Agent tab (D6).
    package static func restoreTitleOrigin(
        windowTitle: String,
        sourceTitle: String,
        autoFollowTitle: Bool?,
        isFork: Bool,
        extraPluginNames: Set<String> = []
    ) -> TmuxWindowTitleOrigin {
        if isFork {
            if autoFollowTitle == true {
                return .automaticFollowing
            }
            if autoFollowTitle == nil, isDefaultPlaceholderTitle(sourceTitle, extraPluginNames: extraPluginNames) {
                return .automaticFollowing
            }
            return .explicitManual
        }
        if autoFollowTitle == true {
            return isDefaultPlaceholderTitle(windowTitle, extraPluginNames: extraPluginNames)
                ? .automaticDefault
                : .automaticFollowing
        }
        if autoFollowTitle == nil, isDefaultPlaceholderTitle(windowTitle, extraPluginNames: extraPluginNames) {
            return .automaticDefault
        }
        return .explicitManual
    }

    /// Resolves the initial tmux window name and ownership origin before
    /// explicit user names, Git worktree names, and system default launch
    /// commands are merged (D2, R1, R4).
    ///
    /// - Explicit user names and Git worktree names always lock via `.explicitManual`.
    /// - System defaults unwrap Vault proxy and `CodexNativeChatLaunch` wrappers
    ///   so the real CLI executable basename (e.g. `"codex"`, not `"python3"`)
    ///   labels the tab.
    /// - Non-placeholder custom executable basenames (e.g. `/opt/bin/my-codex`
    ///   -> `"my-codex"`) use `.automaticFollowing` so automatic session title
    ///   sync stays eligible without weakening `.legacyCustomProtected` on
    ///   pre-upgrade tabs.
    package static func resolvedInitialWindowTitle(
        explicitName: String?,
        worktreeName: String? = nil,
        hasWorktree: Bool = false,
        launch: LaunchCommand? = nil,
        fallbackName: String? = nil,
        extraPluginNames: Set<String> = []
    ) -> InitialWindowTitle {
        if let explicitName, !explicitName.isEmpty {
            return InitialWindowTitle(name: explicitName, origin: .explicitManual)
        }
        if hasWorktree || (worktreeName?.isEmpty == false) {
            return InitialWindowTitle(name: worktreeName, origin: .explicitManual)
        }

        let launchDefaultName: String? = launch.flatMap { wrapped in
            let unwrapped = CodexNativeChatLaunch.unwrapped(wrapped)
            let base = URL(fileURLWithPath: unwrapped.command).lastPathComponent
            return (!base.isEmpty && base != "/") ? base : nil
        }
        let resolvedFallback: String? = fallbackName.flatMap { raw in
            guard !raw.isEmpty else { return nil }
            if raw.contains("/") {
                let base = URL(fileURLWithPath: raw).lastPathComponent
                return (!base.isEmpty && base != "/") ? base : nil
            }
            return raw
        }
        guard let defaultName = launchDefaultName ?? resolvedFallback, !defaultName.isEmpty else {
            return InitialWindowTitle(name: nil, origin: .automaticDefault)
        }
        let origin: TmuxWindowTitleOrigin = isDefaultPlaceholderTitle(defaultName, extraPluginNames: extraPluginNames)
            ? .automaticDefault
            : .automaticFollowing
        return InitialWindowTitle(name: defaultName, origin: origin)
    }
}

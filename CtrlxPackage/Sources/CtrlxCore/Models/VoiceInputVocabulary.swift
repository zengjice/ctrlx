import Foundation

public enum VoiceInputVocabulary {
    public struct Snapshot: Codable, Equatable, Sendable {
        public let terms: [String]
        public let aliasHints: [String]
    }

    public static func snapshot(context: VoiceInputContextSnapshot?, personal: PersonalVocabulary) -> Snapshot {
        let path = context?.paneMetadata.first(where: { $0.hasPrefix("Current path: ") })
            .map { URL(fileURLWithPath: String($0.dropFirst(14)), isDirectory: true).standardizedFileURL.path }
        let relevant = personal.entries.filter { entry in
            guard let project = entry.projectDirectory else { return true }
            guard let path else { return false }
            return path == project || path.hasPrefix(project == "/" ? "/" : project + "/")
        }.sorted { lhs, rhs in
            let a = lhs.projectDirectory?.count ?? 0, b = rhs.projectDirectory?.count ?? 0
            return a == b ? PersonalVocabulary.key(lhs.term) < PersonalVocabulary.key(rhs.term) : a > b
        }
        var selected: [String] = [], seen: Set<String> = []
        for term in relevant.map(\.term) + terms(for: context) where seen.insert(PersonalVocabulary.key(term)).inserted {
            selected.append(term)
            if selected.count == 100 {
                break
            }
        }
        let selectedKeys = Set(selected.map(PersonalVocabulary.key))
        var aliasKeys: Set<String> = []
        var hints: [String] = []
        for entry in relevant where selectedKeys.contains(PersonalVocabulary.key(entry.term)) {
            for alias in entry.aliases where !selectedKeys.contains(PersonalVocabulary.key(alias)) && aliasKeys.insert(PersonalVocabulary.key(alias)).inserted {
                hints.append("\(alias) → \(entry.term)")
                if hints.count == 100 {
                    return .init(terms: selected, aliasHints: hints)
                }
            }
        }
        return .init(terms: selected, aliasHints: hints)
    }

    private static let ctrlXTerms = [
        "Agent",
        "CLI",
        "CtrlX",
        "Orbie",
        "Orbiter",
        "Provider",
        "Proxy",
        "Question",
        "Room",
        "Tab",
        "Workflow",
        "Workflow Run",
        "host",
        "pane",
        "relay",
        "session",
        "terminal",
        "viewer",
        "Voice",
        "会话",
        "标签页",
        "自适应",
        "分栏",
        "工作区",
        "剪贴板",
        "配对",
        "语音输入",
        "自定义",
        "自动排序",
    ]

    private static let agentTerms = [
        "Antigravity",
        "ChatGPT",
        "Claude",
        "Claude Code",
        "Codex",
        "Gemini",
        "GPT",
        "GPT-5",
        "Handoff",
        "MCP",
        "OpenAI",
    ]

    private static let appleTerms = [
        "Apple",
        "Apple Intelligence",
        "iOS",
        "iPad",
        "iPhone",
        "iPhone Air",
        "Mac",
        "MacBook",
        "macOS",
    ]

    private static let developmentTerms = [
        "AGENTS.md",
        "branch",
        "commit",
        "develop",
        "diff",
        "Docker",
        "Git",
        "GitHub",
        "Homebrew",
        "HTTP",
        "Linux",
        "main",
        "Markdown",
        "master",
        "merge",
        "Nginx",
        "rebase",
        "release",
        "SOCKS5",
        "SSH",
        "Swift",
        "SwiftTerm",
        "SwiftUI",
        "tmux",
        "Vapor",
        "WebSocket",
        "worktree",
        "Xcode",
        "xcodebuild",
        "并发",
        "端侧",
        "算力",
        "隐私",
    ]

    private static let infrastructureTerms = [
        "HK",
        "home",
        "office",
        "QCloud",
    ]

    package static let terms = ctrlXTerms
        + agentTerms
        + appleTerms
        + developmentTerms
        + infrastructureTerms

    /// Only use the metadata we captured, never words mined from arbitrary output.
    package static func terms(for context: VoiceInputContextSnapshot?) -> [String] {
        var result = terms
        var seen = Set(terms.map { $0.lowercased() })
        for line in (context?.paneMetadata ?? []).prefix(4) {
            let value: String
            if line.hasPrefix("Current path: ") {
                value = (String(line.dropFirst("Current path: ".count)) as NSString).lastPathComponent
            } else if line.hasPrefix("Session: ") || line.hasPrefix("Window: ") {
                value = String(line.dropFirst(line.hasPrefix("Session: ") ? 9 : 8))
            } else {
                continue
            }
            let pieces = [value] + value.components(separatedBy: CharacterSet(charactersIn: "-_ "))
            for piece in pieces {
                let term = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard
                    (2...48).contains(term.count), term.contains(where: \.isLetter),
                    term.allSatisfy({ $0.isLetter || $0.isNumber || "-_ .".contains($0) }),
                    seen.insert(term.lowercased()).inserted else { continue }
                result.append(term)
                if result.count == terms.count + 8 {
                    return result
                }
            }
        }
        return result
    }
}

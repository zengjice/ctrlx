import CtrlxPluginProtocol
import Dependencies
import DependenciesMacros
import Foundation
#if os(macOS)
    import Darwin
#endif

/// Native resume resolves the saved Provider ID from config.toml, not the original CLI overrides.
@DependencyClient
struct CodexProviderConfigurationClient: Sendable {
    var synchronize: @Sendable (_ command: String, _ roots: [String], _ providers: [CodexProviderProfile]) async throws -> Void
}

#if os(macOS)
    actor CodexProviderSyncCache {
        static let shared = CodexProviderSyncCache()

        struct FileStamp: Equatable, Sendable {
            let device: Int32
            let inode: UInt64
            let size: Int64
            let mtimeSec: Int
            let mtimeNsec: Int

            static func read(root: String) -> Self? {
                let path = URL(fileURLWithPath: root, isDirectory: true)
                    .appendingPathComponent("config.toml").path
                var st = stat()
                guard stat(path, &st) == 0 else { return nil }
                return Self(
                    device: st.st_dev,
                    inode: st.st_ino,
                    size: st.st_size,
                    mtimeSec: st.st_mtimespec.tv_sec,
                    mtimeNsec: st.st_mtimespec.tv_nsec
                )
            }
        }

        struct ProviderFingerprint: Equatable, Sendable {
            let id: String
            let name: String
            let baseURL: String
            let environmentKey: String

            init(_ profile: CodexProviderProfile) {
                self.id = profile.id
                self.name = profile.name
                self.baseURL = profile.baseURL
                self.environmentKey = profile.environmentKey
            }
        }

        private struct Entry {
            var stamp: FileStamp
            var profiles: [String: ProviderFingerprint]
        }

        private var entries: [String: Entry] = [:]
        private var tailsByRoot: [String: Task<Void, Never>] = [:]

        /// Serializes cache check, `config/batchWrite`, and stamp recording per
        /// canonical config root so concurrent updates cannot bind an older
        /// fingerprint to a newer `config.toml` stamp (R05).
        func synchronize(
            root: String,
            providers: [CodexProviderProfile],
            write: @escaping @Sendable () async throws -> Void
        ) async throws {
            let canonical = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
            let previous = tailsByRoot[canonical]
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            let myTail = Task<Void, Never> {
                for await _ in stream { break }
            }
            tailsByRoot[canonical] = myTail
            defer {
                continuation.finish()
                if tailsByRoot[canonical] == myTail {
                    tailsByRoot.removeValue(forKey: canonical)
                }
            }

            if let previous {
                await previous.value
            }
            try Task.checkCancellation()
            if isUpToDate(canonicalRoot: canonical, providers: providers) {
                return
            }
            try await write()
            record(canonicalRoot: canonical, providers: providers)
        }

        private func isUpToDate(canonicalRoot: String, providers: [CodexProviderProfile]) -> Bool {
            guard let entry = entries[canonicalRoot], let current = FileStamp.read(root: canonicalRoot), entry.stamp == current else {
                return false
            }
            return providers.allSatisfy { profile in
                entry.profiles[profile.id] == ProviderFingerprint(profile)
            }
        }

        private func record(canonicalRoot: String, providers: [CodexProviderProfile]) {
            // Verify on-disk `config.toml` from the same open file descriptor as
            // its `FileStamp` before caching; if an external process modified a
            // provider after `config/batchWrite` (or the TOML cannot be proven
            // consistent), skip caching and drop any stale entry (R05).
            guard
                let verified = Self.readVerifiedStampAndContent(root: canonicalRoot),
                Self.configTOMLMatches(verified.content, providers: providers) else {
                entries.removeValue(forKey: canonicalRoot)
                return
            }
            let current = verified.stamp
            var profiles = entries[canonicalRoot]?.stamp == current ? (entries[canonicalRoot]?.profiles ?? [:]) : [:]
            for profile in providers {
                profiles[profile.id] = ProviderFingerprint(profile)
            }
            entries[canonicalRoot] = Entry(stamp: current, profiles: profiles)
        }

        private static func readVerifiedStampAndContent(root: String) -> (stamp: FileStamp, content: String)? {
            let path = URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent("config.toml").path
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }

            let maxBytes = 4 * 1_024 * 1_024
            var stBefore = stat()
            guard fstat(fd, &stBefore) == 0,
                  (stBefore.st_mode & S_IFMT) == S_IFREG,
                  stBefore.st_size >= 0,
                  stBefore.st_size <= maxBytes else {
                return nil
            }
            let stampBefore = FileStamp(
                device: stBefore.st_dev,
                inode: stBefore.st_ino,
                size: stBefore.st_size,
                mtimeSec: stBefore.st_mtimespec.tv_sec,
                mtimeNsec: stBefore.st_mtimespec.tv_nsec
            )

            var data = Data()
            data.reserveCapacity(Int(stBefore.st_size))
            var buffer = [UInt8](repeating: 0, count: 16_384)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 {
                    data.append(buffer, count: count)
                    if data.count > maxBytes { return nil }
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return nil
                }
            }

            // Confirm the file was neither mutated in-place nor replaced on path during read.
            var stAfter = stat()
            var stPath = stat()
            guard fstat(fd, &stAfter) == 0,
                  stat(path, &stPath) == 0 else {
                return nil
            }
            let stampAfter = FileStamp(
                device: stAfter.st_dev,
                inode: stAfter.st_ino,
                size: stAfter.st_size,
                mtimeSec: stAfter.st_mtimespec.tv_sec,
                mtimeNsec: stAfter.st_mtimespec.tv_nsec
            )
            let stampPath = FileStamp(
                device: stPath.st_dev,
                inode: stPath.st_ino,
                size: stPath.st_size,
                mtimeSec: stPath.st_mtimespec.tv_sec,
                mtimeNsec: stPath.st_mtimespec.tv_nsec
            )
            guard stampBefore == stampAfter, stampAfter == stampPath,
                  let content = String(data: data, encoding: .utf8) else {
                return nil
            }
            return (stampAfter, content)
        }

        private enum TOMLValue: Equatable {
            case string(String)
            case bool(Bool)
        }

        /// Strictly confirms that every requested provider's `[model_providers.<id>]`
        /// table in `config.toml` matches the expected values written by
        /// `config/batchWrite`. Any ambiguity, duplicate, or unsupported syntax
        /// touching `model_providers` fails closed (`false`) so caching is skipped.
        static func configTOMLMatches(_ toml: String, providers: [CodexProviderProfile]) -> Bool {
            let targetIDs = Set(providers.map(\.id))
            guard !targetIDs.isEmpty else { return true }

            var parsedByProvider: [String: [String: TOMLValue]] = [:]
            var seenProviderSections: Set<String> = []
            var currentSection: String?
            var currentProviderID: String?
            var multilineDelimiter: String?

            let normalizedTOML = toml.hasPrefix("\u{FEFF}") ? String(toml.dropFirst()) : toml
            for rawLine in normalizedTOML.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)

                if let delimiter = multilineDelimiter {
                    if currentProviderID != nil { return false }
                    if line.contains(delimiter) { multilineDelimiter = nil }
                    continue
                }
                if line.isEmpty || line.hasPrefix("#") { continue }

                if line.hasPrefix("[") {
                    guard let header = stripTOMLComment(line), header.hasSuffix("]") else {
                        return false
                    }
                    // Array-of-tables `[[...]]` cannot validly define a target provider table.
                    if header.hasPrefix("[[") {
                        if header.contains("model_providers") { return false }
                        currentSection = ""
                        currentProviderID = nil
                        continue
                    }
                    let inner = header.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                    currentSection = inner
                    if let segments = parseTOMLKeyPath(inner), segments.first == "model_providers" {
                        if segments.count == 2 {
                            let providerID = segments[1]
                            if targetIDs.contains(providerID) {
                                // Reject duplicate `[model_providers.<id>]` sections.
                                guard seenProviderSections.insert(providerID).inserted else { return false }
                                currentProviderID = providerID
                            } else {
                                currentProviderID = nil
                            }
                        } else if segments.count == 1 {
                            // `[model_providers]` table with dotted sub-keys is ambiguous for our matcher.
                            return false
                        } else if targetIDs.contains(segments[1]) {
                            // Subtable under a target provider (e.g. `[model_providers.<id>.http_headers]`)
                            currentProviderID = nil
                        } else {
                            currentProviderID = nil
                        }
                    } else if inner.contains("model_providers") {
                        return false
                    } else {
                        currentProviderID = nil
                    }
                    continue
                }

                guard let eqIdx = findUnquotedEquals(in: line) else {
                    if currentProviderID != nil { return false }
                    continue
                }
                let rawKey = line[..<eqIdx].trimmingCharacters(in: .whitespaces)
                let rawRHS = line[line.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)

                if let delim = multilineOpenDelimiter(in: rawRHS) {
                    if currentProviderID != nil { return false }
                    if currentSection == nil, rawKey.contains("model_providers") { return false }
                    multilineDelimiter = delim
                    continue
                }

                // Fail closed if top-level dotted/inline `model_providers` assignments exist.
                if currentSection == nil {
                    if rawKey.contains("model_providers") {
                        return false
                    }
                    if let segments = parseTOMLKeyPath(rawKey), segments.first == "model_providers" {
                        return false
                    }
                    continue
                }

                guard let providerID = currentProviderID else { continue }
                guard let keySegments = parseTOMLKeyPath(rawKey), keySegments.count == 1 else {
                    return false
                }
                let key = keySegments[0]
                let watchedKeys: Set<String> = ["name", "base_url", "env_key", "wire_api", "requires_openai_auth"]
                guard watchedKeys.contains(key) else { continue }
                guard parsedByProvider[providerID]?[key] == nil else {
                    // Duplicate key in the same provider table.
                    return false
                }
                guard let cleanedRHS = stripTOMLComment(rawRHS),
                      let value = parseTOMLValue(cleanedRHS) else {
                    return false
                }
                parsedByProvider[providerID, default: [:]][key] = value
            }

            if multilineDelimiter != nil { return false }

            return providers.allSatisfy { profile in
                guard let fields = parsedByProvider[profile.id] else { return false }
                return fields["name"] == .string(profile.name)
                    && fields["base_url"] == .string(profile.baseURL)
                    && fields["env_key"] == .string(profile.environmentKey)
                    && fields["wire_api"] == .string("responses")
                    && fields["requires_openai_auth"] == .bool(false)
            }
        }

        private static func stripTOMLComment(_ text: String) -> String? {
            var inBasic = false
            var inLiteral = false
            var escaped = false
            var index = text.startIndex
            while index < text.endIndex {
                let ch = text[index]
                if inBasic {
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        inBasic = false
                    }
                } else if inLiteral {
                    if ch == "'" { inLiteral = false }
                } else {
                    if ch == "\"" {
                        inBasic = true
                    } else if ch == "'" {
                        inLiteral = true
                    } else if ch == "#" {
                        return text[..<index].trimmingCharacters(in: .whitespaces)
                    }
                }
                index = text.index(after: index)
            }
            guard !inBasic, !inLiteral, !escaped else { return nil }
            return text.trimmingCharacters(in: .whitespaces)
        }

        private static func findUnquotedEquals(in text: String) -> String.Index? {
            var inBasic = false
            var inLiteral = false
            var escaped = false
            var index = text.startIndex
            while index < text.endIndex {
                let ch = text[index]
                if inBasic {
                    if escaped {
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        inBasic = false
                    }
                } else if inLiteral {
                    if ch == "'" {
                        inLiteral = false
                    }
                } else {
                    if ch == "\"" {
                        inBasic = true
                    } else if ch == "'" {
                        inLiteral = true
                    } else if ch == "#" {
                        return nil
                    } else if ch == "=" {
                        return index
                    }
                }
                index = text.index(after: index)
            }
            return nil
        }

        private static func multilineOpenDelimiter(in rhs: String) -> String? {
            for delim in ["\"\"\"", "'''"] where rhs.hasPrefix(delim) {
                let afterOpen = rhs.dropFirst(3)
                return afterOpen.contains(delim) ? nil : delim
            }
            return nil
        }

        private static func parseTOMLKeyPath(_ raw: String) -> [String]? {
            var segments: [String] = []
            var idx = raw.startIndex
            func skipSpaces() {
                while idx < raw.endIndex, raw[idx] == " " || raw[idx] == "\t" {
                    idx = raw.index(after: idx)
                }
            }
            while true {
                skipSpaces()
                guard idx < raw.endIndex else { return nil }
                if raw[idx] == "\"" {
                    guard let (decoded, next) = parseBasicString(raw, from: idx) else { return nil }
                    segments.append(decoded)
                    idx = next
                } else if raw[idx] == "'" {
                    guard let (decoded, next) = parseLiteralString(raw, from: idx) else { return nil }
                    segments.append(decoded)
                    idx = next
                } else {
                    let start = idx
                    while idx < raw.endIndex {
                        let c = raw[idx]
                        if c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-") {
                            idx = raw.index(after: idx)
                        } else {
                            break
                        }
                    }
                    guard idx > start else { return nil }
                    segments.append(String(raw[start..<idx]))
                }
                skipSpaces()
                if idx == raw.endIndex {
                    return segments
                }
                guard raw[idx] == "." else { return nil }
                idx = raw.index(after: idx)
            }
        }

        private static func parseTOMLValue(_ cleaned: String) -> TOMLValue? {
            if cleaned == "true" { return .bool(true) }
            if cleaned == "false" { return .bool(false) }
            if cleaned.hasPrefix("\"") {
                guard let (decoded, next) = parseBasicString(cleaned, from: cleaned.startIndex),
                      next == cleaned.endIndex else { return nil }
                return .string(decoded)
            }
            if cleaned.hasPrefix("'") {
                guard let (decoded, next) = parseLiteralString(cleaned, from: cleaned.startIndex),
                      next == cleaned.endIndex else { return nil }
                return .string(decoded)
            }
            return nil
        }

        private static func parseLiteralString(_ text: String, from start: String.Index) -> (String, String.Index)? {
            guard start < text.endIndex, text[start] == "'" else { return nil }
            var idx = text.index(after: start)
            if text[start...].hasPrefix("'''") { return nil }
            let bodyStart = idx
            while idx < text.endIndex, text[idx] != "'" {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { return nil }
            return (String(text[bodyStart..<idx]), text.index(after: idx))
        }

        private static func parseBasicString(_ text: String, from start: String.Index) -> (String, String.Index)? {
            guard start < text.endIndex, text[start] == "\"" else { return nil }
            if text[start...].hasPrefix("\"\"\"") { return nil }
            var idx = text.index(after: start)
            var result = ""
            while idx < text.endIndex {
                let ch = text[idx]
                if ch == "\"" {
                    return (result, text.index(after: idx))
                }
                if ch == "\\" {
                    idx = text.index(after: idx)
                    guard idx < text.endIndex else { return nil }
                    let esc = text[idx]
                    switch esc {
                    case "\"": result.append("\"")
                    case "\\": result.append("\\")
                    case "n": result.append("\n")
                    case "r": result.append("\r")
                    case "t": result.append("\t")
                    case "b": result.append("\u{08}")
                    case "f": result.append("\u{0C}")
                    case "u",
                         "U":
                        let digits = esc == "u" ? 4 : 8
                        let hexStart = text.index(after: idx)
                        guard let hexEnd = text.index(hexStart, offsetBy: digits, limitedBy: text.endIndex),
                              let scalarValue = UInt32(text[hexStart..<hexEnd], radix: 16),
                              let scalar = Unicode.Scalar(scalarValue) else {
                            return nil
                        }
                        result.append(Character(scalar))
                        idx = text.index(before: hexEnd)
                    default:
                        return nil
                    }
                    idx = text.index(after: idx)
                    continue
                }
                result.append(ch)
                idx = text.index(after: idx)
            }
            return nil
        }
    }
#endif

extension CodexProviderConfigurationClient: DependencyKey {
    static let testValue = Self(synchronize: { _, _, _ in })

    static let liveValue = Self(synchronize: { command, roots, providers in
        guard !providers.isEmpty else { return }
        guard providers.allSatisfy(\.isValid) else {
            throw AgentProviderError("A Codex Provider has invalid settings. Edit it in Settings → Agents → Codex → Providers.")
        }
        #if os(macOS)
            // Let Codex edit TOML and enforce managed policy. Never write a key or
            // change model_provider/model: those remain per-launch choices.
            var visited = Set<String>()
            for root in roots where visited.insert(root).inserted {
                do {
                    try await CodexProviderSyncCache.shared.synchronize(root: root, providers: providers) {
                        _ = try await CodexAppServerProcess().run(command: command, configRoot: root) { server, input in
                            let edits = providers.map { profile -> [String: Any] in
                                [
                                    "keyPath": "model_providers.\(profile.id)",
                                    "mergeStrategy": "upsert",
                                    "value": [
                                        "name": profile.name,
                                        "base_url": profile.baseURL,
                                        "env_key": profile.environmentKey,
                                        "wire_api": "responses",
                                        "requires_openai_auth": false,
                                    ],
                                ]
                            }
                            return try await server.request(2, method: "config/batchWrite", params: ["edits": edits], input: input)
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw AgentProviderError("Could not save Codex Providers for native resume in \(root). Check that the Codex CLI is available and its configuration is writable and valid.")
                }
            }
        #else
            throw AgentProviderError("Codex Provider configuration must be saved on the Mac Host.")
        #endif
    })
}

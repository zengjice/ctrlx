import CtrlxCommon
import CtrlxPluginProtocol
import Dependencies
import Foundation

extension OpenCodePluginCore: AgentSourceSessionForking, AgentSessionResuming, AgentArchivePreviewProviding {
    static let configurationNames: Set = ["OPENCODE_CONFIG_DIR", "OPENCODE_CONFIG", "OPENCODE_DB", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"]

    static func configuration(_ values: [String: String]) throws -> [String: String] {
        guard values.allSatisfy({ configurationNames.contains($0.key) && $0.value.hasPrefix("/") && !$0.value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else {
            throw AgentResumeConfigurationError("OpenCode configuration locations must be verified absolute paths.")
        }
        return values
    }

    static func capture(_ arguments: [String], model: String? = nil) throws -> [String] {
        try AgentResumeArguments.capture(arguments, values: ["--model", "--agent", "--replay-limit"], flags: ["--auto", "--mini", "--pure", "--no-replay"], ignoredValues: ["--session", "--prompt"], ignoredFlags: ["--continue", "--fork"], aliases: ["-m": "--model", "-s": "--session", "-c": "--continue"], valueOverrides: model.map { [("--model", $0)] } ?? [])
    }

    private func verifySession(_ id: String, executable: String, environment: [String: String]) async throws -> String {
        guard id.wholeMatch(of: /ses_[A-Za-z0-9]{1,128}/) != nil else { throw AgentResumeConfigurationError("Invalid OpenCode conversation ID.") }
        @Dependency(ProcessRunner.self) var process
        var environment = environment
        environment["TMUX_PANE"] = ""
        let version = try await process.run(executable, ["--version"], environment, 10)
        guard version.isSuccess, supportsWorkflowCLI(version.stdoutString) else { throw AgentResumeConfigurationError("Fork and Resume require OpenCode 1.18.x.") }
        let result = try await process.run(executable, ["export", "--pure", id], environment, 20)
        struct Info: Decodable { let id: String
            let directory: String
            let parentID: String?
        }
        struct Export: Decodable { let info: Info }
        guard
            result.isSuccess, !result.outputTruncated,
            let data = result.stdoutString.data(using: .utf8), let exported = try? JSONDecoder().decode(Export.self, from: data),
            exported.info.id == id, exported.info.directory.hasPrefix("/"), exported.info.parentID == nil else {
            throw AgentResumeConfigurationError("The native OpenCode conversation is unavailable or is not a root session. Check its configuration and data directory.")
        }
        return exported.info.directory
    }

    public func commandForFork(sessionID: String, projectPath: String) async throws -> AgentForkLaunch {
        try await fork(sessionID: sessionID, projectPath: projectPath, source: nil, inherit: false)
    }

    public func commandForFork(sessionID: String, projectPath: String, locatingWith invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID: sessionID, projectPath: projectPath, source: invocation, inherit: false)
    }

    public func commandForFork(sessionID: String, projectPath: String, inheriting invocation: AgentResumeInvocation) async throws -> AgentForkLaunch {
        try await fork(sessionID: sessionID, projectPath: projectPath, source: invocation, inherit: true)
    }

    private func fork(sessionID: String, projectPath: String, source: AgentResumeInvocation?, inherit: Bool) async throws -> AgentForkLaunch {
        guard projectPath.hasPrefix("/") else { throw AgentResumeConfigurationError("Choose an absolute Host directory.") }
        let environment = try Self.configuration((source?.configurationRoots ?? [:]).filter { Self.configurationNames.contains($0.key) })
        let executable = source?.executable ?? command
        if let version = source?.version, !supportsWorkflowCLI(version) {
            throw AgentResumeConfigurationError("OpenCode Fork requires a verified 1.18.x CLI.")
        }
        let sourceDirectory = try await verifySession(sessionID, executable: executable, environment: environment)
        guard URL(fileURLWithPath: sourceDirectory).standardizedFileURL == URL(fileURLWithPath: projectPath).standardizedFileURL else {
            throw AgentResumeConfigurationError("OpenCode 1.18 Fork keeps the source conversation directory. Use current-directory Fork; other-directory and worktree Fork are not supported by this CLI.")
        }
        let options = try inherit ? Self.capture(source?.arguments ?? [], model: source?.modelSelection?.model) : []
        return .init(command: .init(command: executable, args: options + ["--session", sessionID, "--fork"], env: environment))
    }

    public func recoveryDescriptor(sessionID: String, projectPath: String, invocation: AgentResumeInvocation?) async throws -> AgentResumeDescriptor {
        let roots = try Self.configuration((invocation?.configurationRoots ?? [:]).filter { Self.configurationNames.contains($0.key) })
        let root = roots["OPENCODE_CONFIG_DIR"] ?? URL(fileURLWithPath: roots["XDG_CONFIG_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config").path).appendingPathComponent("opencode").path
        return try .init(pluginID: Self.pluginID, sessionID: sessionID, projectPath: projectPath, configurationRoot: root, usesDefaultConfiguration: roots.isEmpty, executable: invocation?.executable ?? command, cliVersion: invocation?.version, arguments: Self.capture(invocation?.arguments ?? []), automaticResumeUnavailableReason: invocation == nil ? "The OpenCode startup configuration has not been recorded." : nil, configurationRoots: roots)
    }

    public func manualResumeUnavailableReason(_ descriptor: AgentResumeDescriptor, unavailableCaptureReason _: String?) async -> String? {
        descriptor.automaticResumeUnavailableReason
    }

    public func commandForResume(_ descriptor: AgentResumeDescriptor) async throws -> AgentForkLaunch {
        guard descriptor.pluginID == Self.pluginID, descriptor.projectPath.hasPrefix("/"), descriptor.configurationRoot.hasPrefix("/") else {
            throw AgentResumeConfigurationError("Invalid OpenCode recovery configuration.")
        }
        if let reason = descriptor.automaticResumeUnavailableReason {
            throw AgentResumeConfigurationError(reason)
        }
        let executable = descriptor.executable ?? command
        let environment = try Self.configuration(descriptor.configurationRoots ?? ["OPENCODE_CONFIG_DIR": descriptor.configurationRoot])
        let sourceDirectory = try await verifySession(descriptor.sessionID, executable: executable, environment: environment)
        guard URL(fileURLWithPath: sourceDirectory).standardizedFileURL == URL(fileURLWithPath: descriptor.projectPath).standardizedFileURL else {
            throw AgentResumeConfigurationError("The OpenCode conversation directory changed. Resume it in its native directory.")
        }
        return try .init(command: .init(command: executable, args: Self.capture(descriptor.arguments) + ["--session", descriptor.sessionID], env: environment))
    }

    static let archivePreviewMaxStderrBytes = 64 * 1_024
    static let archivePreviewTimeoutSeconds: TimeInterval = 7

    public func archivePreview(sessionID: String, invocation: AgentResumeInvocation?) async throws -> AgentArchivePreview? {
        guard sessionID.wholeMatch(of: /ses_[A-Za-z0-9]{1,128}/) != nil else { return nil }
        var environment = try Self.configuration((invocation?.configurationRoots ?? [:]).filter { Self.configurationNames.contains($0.key) })
        environment["TMUX_PANE"] = ""
        let executable = invocation?.executable ?? command
        @Dependency(ProcessRunner.self) var process
        let scanner = LockIsolated(ArchiveExportStreamScanner(expectedID: sessionID))
        let result = try await process.runStreamingCancellable(
            executable,
            ["export", "--pure", sessionID],
            environment,
            Self.archivePreviewTimeoutSeconds,
            Self.archivePreviewMaxStderrBytes,
            { chunk in
                scanner.withValue { $0.feed(chunk) }
            }
        )
        guard result.isSuccess else {
            let detail = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AgentResumeConfigurationError(
                detail.isEmpty
                    ? "Failed to inspect OpenCode conversation history before closing (exit \(result.exitCode))."
                    : "Failed to inspect OpenCode conversation history before closing: \(detail)"
            )
        }
        switch scanner.withValue({ $0.finish() }) {
        case let .preview(preview):
            return preview
        case .subagent:
            return nil
        case .invalid:
            throw AgentResumeConfigurationError("OpenCode conversation export could not be verified before closing.")
        }
    }

    enum ParsedArchiveExport: Equatable {
        case preview(AgentArchivePreview)
        case subagent
        case invalid
    }

    static func parseArchivePreview(from data: Data, expectedID: String) -> AgentArchivePreview? {
        var scanner = ArchiveExportStreamScanner(expectedID: expectedID)
        scanner.feed(data)
        guard case let .preview(preview) = scanner.finish() else {
            return nil
        }
        return preview
    }

    /// Strict, O(1)-memory push-based RFC 8259 JSON scanner for `opencode export --pure`.
    /// Preserves exact message and part boundaries across arbitrary chunk splits while capping
    /// captured text bytes so multi-megabyte exports never blow memory or misattribute part flags.
    struct ArchiveExportStreamScanner: Sendable {
        private static let maxNestingDepth = 128
        private static let maxKeyBytes = 64
        private static let maxSmallStringBytes = 4 * 1_024
        private static let maxTextCaptureBytes = 2_048
        private static let maxPrimitiveBytes = 64

        private enum ContainerKind {
            case rootObject
            case rootInfoObject
            case messagesArray
            case messageObject
            case messageInfoObject
            case partsArray
            case partObject
            case ignoredObject
            case ignoredArray

            var isObject: Bool {
                switch self {
                case .rootObject,
                     .rootInfoObject,
                     .messageObject,
                     .messageInfoObject,
                     .partObject,
                     .ignoredObject:
                    return true
                case .messagesArray,
                     .partsArray,
                     .ignoredArray:
                    return false
                }
            }
        }

        private enum FrameState {
            case expectKeyOrEnd
            case expectKey
            case expectColon
            case expectValue
            case expectCommaOrEnd
            case expectArrayValueOrEnd
            case expectArrayValue
        }

        private struct Frame {
            let kind: ContainerKind
            var state: FrameState
            var currentKey: String?
        }

        private enum StringCaptureTarget {
            case key
            case exactSmall
            case boundedText
            case discard
        }

        private struct MessageAccumulator {
            var role: String?
            var hasVisiblePart = false
            var visibleTextBytes = Data()
            var visibleTextPartsCount = 0

            mutating func appendVisibleText(_ text: String) {
                if visibleTextPartsCount > 0 {
                    if visibleTextBytes.count < ArchiveExportStreamScanner.maxTextCaptureBytes {
                        visibleTextBytes.append(UInt8(ascii: "\n"))
                    }
                }
                visibleTextPartsCount += 1
                if visibleTextBytes.count < ArchiveExportStreamScanner.maxTextCaptureBytes {
                    let remaining = ArchiveExportStreamScanner.maxTextCaptureBytes - visibleTextBytes.count
                    let utf8 = Data(text.utf8)
                    if utf8.count <= remaining {
                        visibleTextBytes.append(utf8)
                    } else {
                        var slice = utf8.prefix(remaining)
                        while let last = slice.last, (last & 0xC0) == 0x80 {
                            slice = slice.dropLast()
                        }
                        if let last = slice.last, (last & 0xC0) == 0xC0 {
                            slice = slice.dropLast()
                        }
                        visibleTextBytes.append(slice)
                    }
                }
            }

            var trimmedText: String {
                let raw = String(bytes: visibleTextBytes, encoding: .utf8) ?? ""
                return raw.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        private struct PartAccumulator {
            var type: String?
            var text: String?
            var synthetic = false
            var ignored = false
        }

        private let expectedID: String
        private var failed = false
        private var rootStarted = false
        private var rootCompleted = false
        private var stack: [Frame] = []

        // Top-level info metadata
        private var sawRootInfo = false
        private var rootID: String?
        private var rootDirectory: String?
        private var rootParentID: String?

        // Active message / part accumulators
        private var currentMessage = MessageAccumulator()
        private var currentPart = PartAccumulator()

        // Final preview output
        private var hasUserMessage = false
        private var sawFirstUserTurn = false
        private var firstPrompt: String?
        private var lastReply: String?

        // Lexer state (persists seamlessly across chunk boundaries)
        private var inString = false
        private var stringEscaped = false
        private var unicodeHexCount = 0
        private var unicodeHexValue: UInt32 = 0
        private var pendingHighSurrogate: UInt16?
        private var stringTarget: StringCaptureTarget = .discard
        private var stringBuffer = Data()
        private var stringOverflowed = false
        private var stringCaptureStopped = false
        private var stringHasNonWhitespace = false
        private var stringIsKey = false

        private var primitiveBytes = Data()

        init(expectedID: String) {
            self.expectedID = expectedID
        }

        mutating func feed(_ chunk: Data) {
            guard !failed else { return }
            for byte in chunk {
                if failed {
                    return
                }
                processByte(byte)
            }
        }

        mutating func finish() -> ParsedArchiveExport {
            if !primitiveBytes.isEmpty {
                commitPrimitive()
            }
            guard
                !failed,
                rootCompleted,
                stack.isEmpty,
                !inString,
                sawRootInfo,
                let id = rootID, id == expectedID,
                let directory = rootDirectory, directory.hasPrefix("/") else {
                return .invalid
            }
            if rootParentID != nil {
                return .subagent
            }
            return .preview(AgentArchivePreview(
                hasUserMessage: hasUserMessage,
                firstPrompt: firstPrompt,
                lastReply: lastReply
            ))
        }

        // MARK: - Byte-Level Lexer

        private mutating func processByte(_ byte: UInt8) {
            if inString {
                processStringByte(byte)
                return
            }

            if !primitiveBytes.isEmpty {
                if isDelimiterOrWhitespace(byte) {
                    commitPrimitive()
                    if failed {
                        return
                    }
                    // Fall through to process delimiter/whitespace.
                } else {
                    guard primitiveBytes.count < Self.maxPrimitiveBytes else {
                        failed = true
                        return
                    }
                    primitiveBytes.append(byte)
                    return
                }
            }

            if isJSONWhitespace(byte) {
                return
            }

            if rootCompleted {
                failed = true
                return
            }

            if !rootStarted {
                guard byte == UInt8(ascii: "{") else {
                    failed = true
                    return
                }
                rootStarted = true
                stack.append(Frame(kind: .rootObject, state: .expectKeyOrEnd, currentKey: nil))
                return
            }

            guard let topIndex = stack.indices.last else {
                failed = true
                return
            }

            switch byte {
            case UInt8(ascii: "\""):
                beginString(topIndex: topIndex)
            case UInt8(ascii: ":"):
                guard stack[topIndex].kind.isObject, stack[topIndex].state == .expectColon else {
                    failed = true
                    return
                }
                stack[topIndex].state = .expectValue
            case UInt8(ascii: ","):
                guard stack[topIndex].state == .expectCommaOrEnd else {
                    failed = true
                    return
                }
                stack[topIndex].currentKey = nil
                stack[topIndex].state = stack[topIndex].kind.isObject ? .expectKey : .expectArrayValue
            case UInt8(ascii: "{"):
                beginNestedObject(parentIndex: topIndex)
            case UInt8(ascii: "}"):
                endCurrentObject(topIndex: topIndex)
            case UInt8(ascii: "["):
                beginNestedArray(parentIndex: topIndex)
            case UInt8(ascii: "]"):
                endCurrentArray(topIndex: topIndex)
            default:
                guard canAcceptValue(at: topIndex) else {
                    failed = true
                    return
                }
                primitiveBytes.removeAll(keepingCapacity: true)
                primitiveBytes.append(byte)
            }
        }

        private func isJSONWhitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }

        private func isDelimiterOrWhitespace(_ byte: UInt8) -> Bool {
            isJSONWhitespace(byte)
                || byte == UInt8(ascii: ",")
                || byte == UInt8(ascii: "}")
                || byte == UInt8(ascii: "]")
        }

        private func canAcceptValue(at topIndex: Int) -> Bool {
            let state = stack[topIndex].state
            return state == .expectValue || state == .expectArrayValueOrEnd || state == .expectArrayValue
        }

        private enum ValueKind {
            case object
            case array
            case string
            case bool
            case null
            case number
        }

        /// Enforces the exact type contract of recognized export fields while leaving unknown
        /// extension fields ignored for forward compatibility with future OpenCode schemas.
        private func isValidValueKind(_ actual: ValueKind, in parent: Frame) -> Bool {
            switch parent.kind {
            case .rootObject:
                switch parent.currentKey {
                case "info":
                    return actual == .object
                case "messages":
                    return actual == .array || actual == .null
                default:
                    return true
                }
            case .rootInfoObject:
                switch parent.currentKey {
                case "id",
                     "directory":
                    return actual == .string
                case "parentID":
                    return actual == .string || actual == .null
                default:
                    return true
                }
            case .messagesArray:
                return actual == .object
            case .messageObject:
                switch parent.currentKey {
                case "info":
                    return actual == .object || actual == .null
                case "parts":
                    return actual == .array || actual == .null
                default:
                    return true
                }
            case .messageInfoObject:
                switch parent.currentKey {
                case "role":
                    return actual == .string || actual == .null
                default:
                    return true
                }
            case .partsArray:
                return actual == .object
            case .partObject:
                switch parent.currentKey {
                case "type",
                     "text":
                    return actual == .string || actual == .null
                case "synthetic",
                     "ignored":
                    return actual == .bool || actual == .null
                default:
                    return true
                }
            case .ignoredObject,
                 .ignoredArray:
                return true
            }
        }

        // MARK: - Containers

        private mutating func beginNestedObject(parentIndex: Int) {
            guard canAcceptValue(at: parentIndex), stack.count < Self.maxNestingDepth else {
                failed = true
                return
            }
            let parent = stack[parentIndex]
            guard isValidValueKind(.object, in: parent) else {
                failed = true
                return
            }
            let childKind: ContainerKind
            switch parent.kind {
            case .rootObject where parent.currentKey == "info":
                sawRootInfo = true
                rootID = nil
                rootDirectory = nil
                rootParentID = nil
                childKind = .rootInfoObject
            case .messagesArray:
                currentMessage = MessageAccumulator()
                childKind = .messageObject
            case .messageObject where parent.currentKey == "info":
                childKind = .messageInfoObject
            case .partsArray:
                currentPart = PartAccumulator()
                childKind = .partObject
            default:
                childKind = .ignoredObject
            }
            stack[parentIndex].state = .expectCommaOrEnd
            stack.append(Frame(kind: childKind, state: .expectKeyOrEnd, currentKey: nil))
        }

        private mutating func endCurrentObject(topIndex: Int) {
            let frame = stack[topIndex]
            guard frame.kind.isObject, frame.state == .expectKeyOrEnd || frame.state == .expectCommaOrEnd else {
                failed = true
                return
            }
            stack.removeLast()
            switch frame.kind {
            case .partObject:
                finalizePart()
            case .messageObject:
                finalizeMessage()
            case .rootObject:
                rootCompleted = true
            default:
                break
            }
        }

        private mutating func beginNestedArray(parentIndex: Int) {
            guard canAcceptValue(at: parentIndex), stack.count < Self.maxNestingDepth else {
                failed = true
                return
            }
            let parent = stack[parentIndex]
            guard isValidValueKind(.array, in: parent) else {
                failed = true
                return
            }
            let childKind: ContainerKind
            switch parent.kind {
            case .rootObject where parent.currentKey == "messages":
                childKind = .messagesArray
            case .messageObject where parent.currentKey == "parts":
                childKind = .partsArray
            default:
                childKind = .ignoredArray
            }
            stack[parentIndex].state = .expectCommaOrEnd
            stack.append(Frame(kind: childKind, state: .expectArrayValueOrEnd, currentKey: nil))
        }

        private mutating func endCurrentArray(topIndex: Int) {
            let frame = stack[topIndex]
            guard !frame.kind.isObject, frame.state == .expectArrayValueOrEnd || frame.state == .expectCommaOrEnd else {
                failed = true
                return
            }
            stack.removeLast()
        }

        // MARK: - String Parsing

        private mutating func beginString(topIndex: Int) {
            let frame = stack[topIndex]
            if frame.kind.isObject, frame.state == .expectKeyOrEnd || frame.state == .expectKey {
                stringIsKey = true
                switch frame.kind {
                case .rootObject,
                     .rootInfoObject,
                     .messageObject,
                     .messageInfoObject,
                     .partObject:
                    stringTarget = .key
                default:
                    stringTarget = .discard
                }
            } else if canAcceptValue(at: topIndex) {
                stringIsKey = false
                stringTarget = stringValueTarget(for: frame)
            } else {
                failed = true
                return
            }
            inString = true
            stringEscaped = false
            unicodeHexCount = 0
            unicodeHexValue = 0
            pendingHighSurrogate = nil
            stringOverflowed = false
            stringCaptureStopped = false
            stringHasNonWhitespace = false
            stringBuffer.removeAll(keepingCapacity: true)
        }

        private func stringValueTarget(for frame: Frame) -> StringCaptureTarget {
            guard frame.kind.isObject, let key = frame.currentKey else { return .discard }
            switch (frame.kind, key) {
            case (.rootInfoObject, "id"),
                 (.rootInfoObject, "directory"),
                 (.rootInfoObject, "parentID"),
                 (.messageInfoObject, "role"),
                 (.partObject, "type"):
                return .exactSmall
            case (.partObject, "text"):
                return .boundedText
            default:
                return .discard
            }
        }

        private mutating func processStringByte(_ byte: UInt8) {
            if unicodeHexCount > 0 {
                guard let nibble = hexValue(byte) else {
                    failed = true
                    return
                }
                unicodeHexValue = (unicodeHexValue << 4) | nibble
                unicodeHexCount -= 1
                if unicodeHexCount == 0 {
                    emitUnicodeUnit(UInt16(unicodeHexValue))
                }
                return
            }

            if stringEscaped {
                stringEscaped = false
                if byte == UInt8(ascii: "u") {
                    unicodeHexCount = 4
                    unicodeHexValue = 0
                    return
                }
                flushPendingSurrogateIfNeeded()
                let decoded: UInt8
                switch byte {
                case UInt8(ascii: "\""): decoded = UInt8(ascii: "\"")
                case UInt8(ascii: "\\"): decoded = UInt8(ascii: "\\")
                case UInt8(ascii: "/"): decoded = UInt8(ascii: "/")
                case UInt8(ascii: "b"): decoded = 0x08
                case UInt8(ascii: "f"): decoded = 0x0C
                case UInt8(ascii: "n"): decoded = 0x0A
                case UInt8(ascii: "r"): decoded = 0x0D
                case UInt8(ascii: "t"): decoded = 0x09
                default:
                    failed = true
                    return
                }
                appendCapturedByte(decoded)
                return
            }

            if byte == UInt8(ascii: "\\") {
                stringEscaped = true
                return
            }

            if byte == UInt8(ascii: "\"") {
                flushPendingSurrogateIfNeeded()
                inString = false
                commitString()
                return
            }

            // RFC 8259 forbids unescaped control characters (0x00...0x1F) inside strings.
            guard byte >= 0x20 else {
                failed = true
                return
            }

            flushPendingSurrogateIfNeeded()
            appendCapturedByte(byte)
        }

        private mutating func emitUnicodeUnit(_ unit: UInt16) {
            if let high = pendingHighSurrogate {
                pendingHighSurrogate = nil
                if (0xDC00...0xDFFF).contains(unit) {
                    let combined = 0x10000 + ((UInt32(high - 0xD800) << 10) | UInt32(unit - 0xDC00))
                    if let scalar = UnicodeScalar(combined) {
                        appendCapturedScalar(scalar)
                    }
                    return
                }
                // Lone high surrogate followed by non-low unit: emit replacement, then handle `unit`.
                appendCapturedScalar("\u{FFFD}")
            }
            if (0xD800...0xDBFF).contains(unit) {
                pendingHighSurrogate = unit
            } else if (0xDC00...0xDFFF).contains(unit) {
                appendCapturedScalar("\u{FFFD}")
            } else if let scalar = UnicodeScalar(unit) {
                appendCapturedScalar(scalar)
            }
        }

        private mutating func flushPendingSurrogateIfNeeded() {
            guard pendingHighSurrogate != nil else { return }
            pendingHighSurrogate = nil
            appendCapturedScalar("\u{FFFD}")
        }

        private mutating func appendCapturedScalar(_ scalar: UnicodeScalar) {
            guard stringTarget != .discard else { return }
            if stringTarget == .boundedText, !stringHasNonWhitespace, scalar.properties.isWhitespace {
                return
            }
            if stringTarget == .boundedText {
                stringHasNonWhitespace = true
            }
            let encoded = Array(String(scalar).utf8)
            switch stringTarget {
            case .key:
                if stringBuffer.count + encoded.count <= Self.maxKeyBytes {
                    stringBuffer.append(contentsOf: encoded)
                } else {
                    stringOverflowed = true
                }
            case .exactSmall:
                if stringBuffer.count + encoded.count <= Self.maxSmallStringBytes {
                    stringBuffer.append(contentsOf: encoded)
                } else {
                    stringOverflowed = true
                }
            case .boundedText:
                guard !stringCaptureStopped else { return }
                if stringBuffer.count + encoded.count <= Self.maxTextCaptureBytes {
                    stringBuffer.append(contentsOf: encoded)
                } else {
                    stringCaptureStopped = true
                }
            case .discard:
                break
            }
        }

        private mutating func appendCapturedByte(_ byte: UInt8) {
            switch stringTarget {
            case .discard:
                return
            case .key:
                if stringBuffer.count < Self.maxKeyBytes {
                    stringBuffer.append(byte)
                } else {
                    stringOverflowed = true
                }
            case .exactSmall:
                if stringBuffer.count < Self.maxSmallStringBytes {
                    stringBuffer.append(byte)
                } else {
                    stringOverflowed = true
                }
            case .boundedText:
                guard !stringCaptureStopped else { return }
                if !stringHasNonWhitespace, isJSONWhitespace(byte) {
                    return
                }
                stringHasNonWhitespace = true
                if stringBuffer.count < Self.maxTextCaptureBytes {
                    stringBuffer.append(byte)
                } else if (byte & 0xC0) == 0x80, stringBuffer.count < Self.maxTextCaptureBytes + 4 {
                    // Finish the in-progress multi-byte UTF-8 character without splitting it.
                    stringBuffer.append(byte)
                } else {
                    stringCaptureStopped = true
                }
            }
        }

        private func hexValue(_ byte: UInt8) -> UInt32? {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                return UInt32(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"):
                return UInt32(byte - UInt8(ascii: "a") + 10)
            case UInt8(ascii: "A")...UInt8(ascii: "F"):
                return UInt32(byte - UInt8(ascii: "A") + 10)
            default:
                return nil
            }
        }

        private mutating func commitString() {
            guard let topIndex = stack.indices.last else {
                failed = true
                return
            }
            if stringIsKey {
                let key = stringOverflowed ? nil : String(bytes: stringBuffer, encoding: .utf8)
                stack[topIndex].currentKey = key
                stack[topIndex].state = .expectColon
                return
            }

            stack[topIndex].state = .expectCommaOrEnd
            let frame = stack[topIndex]
            guard isValidValueKind(.string, in: frame) else {
                failed = true
                return
            }
            guard frame.kind.isObject, let key = frame.currentKey else { return }

            switch (frame.kind, key) {
            case (.rootInfoObject, "id"):
                if !stringOverflowed, let value = String(bytes: stringBuffer, encoding: .utf8) {
                    rootID = value
                } else {
                    failed = true
                }
            case (.rootInfoObject, "directory"):
                if !stringOverflowed, let value = String(bytes: stringBuffer, encoding: .utf8) {
                    rootDirectory = value
                } else {
                    failed = true
                }
            case (.rootInfoObject, "parentID"):
                if !stringOverflowed, let value = String(bytes: stringBuffer, encoding: .utf8) {
                    rootParentID = value
                } else {
                    failed = true
                }
            case (.messageInfoObject, "role"):
                if !stringOverflowed, let value = String(bytes: stringBuffer, encoding: .utf8) {
                    currentMessage.role = value
                } else {
                    failed = true
                }
            case (.partObject, "type"):
                if !stringOverflowed, let value = String(bytes: stringBuffer, encoding: .utf8) {
                    currentPart.type = value
                } else {
                    failed = true
                }
            case (.partObject, "text"):
                currentPart.text = Self.decodeUTF8TrimmingTail(stringBuffer)
            default:
                break
            }
        }

        // MARK: - Primitive Parsing

        private mutating func commitPrimitive() {
            defer { primitiveBytes.removeAll(keepingCapacity: true) }
            guard let topIndex = stack.indices.last else {
                failed = true
                return
            }
            let token = String(bytes: primitiveBytes, encoding: .ascii)
            let boolValue: Bool?
            let valueKind: ValueKind
            switch token {
            case "true":
                boolValue = true
                valueKind = .bool
            case "false":
                boolValue = false
                valueKind = .bool
            case "null":
                boolValue = nil
                valueKind = .null
            default:
                guard let token, Self.isValidJSONNumber(token) else {
                    failed = true
                    return
                }
                boolValue = nil
                valueKind = .number
            }

            stack[topIndex].state = .expectCommaOrEnd
            let frame = stack[topIndex]
            guard isValidValueKind(valueKind, in: frame) else {
                failed = true
                return
            }
            guard frame.kind.isObject, let key = frame.currentKey else { return }

            switch (frame.kind, key) {
            case (.rootInfoObject, "parentID"):
                rootParentID = nil
            case (.messageInfoObject, "role"):
                currentMessage.role = nil
            case (.partObject, "type"):
                currentPart.type = nil
            case (.partObject, "text"):
                currentPart.text = nil
            case (.partObject, "synthetic"):
                currentPart.synthetic = boolValue ?? false
            case (.partObject, "ignored"):
                currentPart.ignored = boolValue ?? false
            default:
                break
            }
        }

        private static func isValidJSONNumber(_ token: String) -> Bool {
            token.wholeMatch(of: /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/) != nil
        }

        private static func decodeUTF8TrimmingTail(_ data: Data) -> String {
            var candidate = data
            for _ in 0..<4 {
                if let text = String(bytes: candidate, encoding: .utf8) {
                    return text
                }
                guard !candidate.isEmpty else { break }
                candidate = candidate.dropLast()
            }
            return ""
        }

        // MARK: - Semantic Finalization

        private mutating func finalizePart() {
            guard !currentPart.synthetic, !currentPart.ignored else { return }
            currentMessage.hasVisiblePart = true
            if currentPart.type == "text", let text = currentPart.text {
                currentMessage.appendVisibleText(text)
            }
        }

        private mutating func finalizeMessage() {
            let text = currentMessage.trimmedText
            if currentMessage.role == "user", !text.isEmpty || currentMessage.hasVisiblePart {
                hasUserMessage = true
                if !sawFirstUserTurn {
                    sawFirstUserTurn = true
                    if !text.isEmpty {
                        firstPrompt = text
                    }
                }
            } else if currentMessage.role == "assistant", !text.isEmpty {
                lastReply = text
            }
        }
    }
}

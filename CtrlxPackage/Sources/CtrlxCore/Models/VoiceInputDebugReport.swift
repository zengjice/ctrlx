import Foundation

/// Best-effort local redaction for voice debug logs before writing to disk.
/// Preserves transcripts, corrections and terminal context while masking
/// recognizable credentials; unrecognized sensitive text may remain.
package enum VoiceInputDebugRedactor {
    private struct Rule: Sendable {
        package let regex: NSRegularExpression
        package let template: String
        package let requiredSubstrings: [String]
        package let anyOfSubstrings: [String]
        package let caseInsensitiveCheck: Bool

        package init?(
            _ pattern: String,
            template: String,
            options: NSRegularExpression.Options = [],
            requires requiredSubstrings: [String] = [],
            anyOf anyOfSubstrings: [String] = [],
            caseInsensitiveCheck: Bool = false
        ) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
                return nil
            }
            self.regex = regex
            self.template = template
            self.requiredSubstrings = requiredSubstrings
            self.anyOfSubstrings = anyOfSubstrings
            self.caseInsensitiveCheck = caseInsensitiveCheck
        }

        package func shouldRun(on text: String) -> Bool {
            for token in requiredSubstrings {
                let matched = caseInsensitiveCheck
                    ? text.range(of: token, options: .caseInsensitive) != nil
                    : text.contains(token)
                if !matched {
                    return false
                }
            }
            if !anyOfSubstrings.isEmpty {
                let matchedAny = anyOfSubstrings.contains { token in
                    caseInsensitiveCheck
                        ? text.range(of: token, options: .caseInsensitive) != nil
                        : text.contains(token)
                }
                if !matchedAny {
                    return false
                }
            }
            return true
        }
    }

    private static let sensitiveKey =
        #"[A-Za-z0-9_]{0,64}(?:api[_-]?key|secret|token|password|passwd|private[_-]?key|access[_-]?key|auth[_-]?key|credential|cookie)"#
    private static let cookieKey = #"[A-Za-z0-9_-]{0,64}cookie"#

    private static let rules: [Rule] = [
        // PEM private keys
        Rule(
            #"-----BEGIN [A-Z0-9 ]{0,40}PRIVATE KEY-----[\s\S]{0,16384}?-----END [A-Z0-9 ]{0,40}PRIVATE KEY-----"#,
            template: "[REDACTED_PRIVATE_KEY]",
            requires: ["PRIVATE KEY"]
        ),
        // HTTP Authorization headers (raw and JSON/quoted) and Bearer/Basic tokens
        Rule(
            #"\b(authorization(?:\\?["'])?\s*[:=]\s*(?:\\?["'])?)(bearer|basic)(\s+)[A-Za-z0-9._~+/=-]{8,}"#,
            template: "$1$2$3[REDACTED]",
            options: [.caseInsensitive],
            requires: ["authorization"],
            caseInsensitiveCheck: true
        ),
        Rule(
            #"\b(bearer\s+)[A-Za-z0-9._~+/=-]{12,}"#,
            template: "$1[REDACTED]",
            options: [.caseInsensitive],
            requires: ["bearer"],
            caseInsensitiveCheck: true
        ),
        // URL embedded credentials (scheme://user:password@host) — left-anchored bounded scheme + possessive segments avoid O(n²) backtracking without truncating long credentials
        Rule(
            #"(?<![A-Za-z0-9+.-])([A-Za-z][A-Za-z0-9+.-]{0,15}://[^/\s:@]++:)([^/\s@]++)(@)"#,
            template: "$1[REDACTED]$3",
            requires: ["://", "@"]
        ),
        // Common provider API keys, personal tokens and JWTs
        Rule(#"\bsk-(?:proj-|ant-|live-|test-)?[A-Za-z0-9_-]{16,}\b"#, template: "[REDACTED]", requires: ["sk-"]),
        Rule(#"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"#, template: "[REDACTED]", requires: ["_"]),
        Rule(#"\bgithub_pat_[A-Za-z0-9_]{20,}\b"#, template: "[REDACTED]", requires: ["github_pat_"]),
        Rule(#"\bxox[baprs]-[A-Za-z0-9-]{16,}\b"#, template: "[REDACTED]", requires: ["xox"]),
        Rule(#"\bAIza[0-9A-Za-z_-]{20,}\b"#, template: "[REDACTED]", requires: ["AIza"]),
        Rule(#"\bAKIA[0-9A-Z]{16}\b"#, template: "[REDACTED]", requires: ["AKIA"]),
        Rule(#"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"#, template: "[REDACTED]", requires: ["eyJ"]),
        // Multi-field Cookie / Set-Cookie values (JSON, quoted shell flags, raw HTTP headers)
        Rule(
            #"(?<![A-Za-z0-9_])(\#(cookieKey)["']?\s*[:=]\s*")((?:\\.|[^"\\\r\n]){3,})(")"#,
            template: "$1[REDACTED]$3",
            options: [.caseInsensitive],
            requires: ["cookie"],
            anyOf: [":", "="],
            caseInsensitiveCheck: true
        ),
        Rule(
            #"(?<![A-Za-z0-9_])(\#(cookieKey)["']?\s*[:=]\s*')([^'\r\n]{3,})(')"#,
            template: "$1[REDACTED]$3",
            options: [.caseInsensitive],
            requires: ["cookie"],
            anyOf: [":", "="],
            caseInsensitiveCheck: true
        ),
        Rule(
            #"(?<![A-Za-z0-9_])(\#(cookieKey)\\"\s*[:=]\s*\\")([^"\\\r\n]{3,})(\\")"#,
            template: "$1[REDACTED]$3",
            options: [.caseInsensitive],
            requires: ["cookie"],
            anyOf: [":", "="],
            caseInsensitiveCheck: true
        ),
        Rule(
            #"('(?:set-)?cookie\s*[:=]\s*)([^'\r\n]{3,})(')"#,
            template: "$1[REDACTED]$3",
            options: [.caseInsensitive],
            requires: ["cookie"],
            anyOf: [":", "="],
            caseInsensitiveCheck: true
        ),
        Rule(
            #"("(?:set-)?cookie\s*[:=]\s*)([^"\r\n]{3,})(")"#,
            template: "$1[REDACTED]$3",
            options: [.caseInsensitive],
            requires: ["cookie"],
            anyOf: [":", "="],
            caseInsensitiveCheck: true
        ),
        Rule(
            #"(?<![A-Za-z0-9_'"-])(\#(cookieKey)\s*[:=]\s*)(?!["'])([^\r\n]{3,})"#,
            template: "$1[REDACTED]",
            options: [.caseInsensitive],
            requires: ["cookie"],
            anyOf: [":", "="],
            caseInsensitiveCheck: true
        ),
        // Sensitive key-value / JSON / environment assignments (excludes bare PWD)
        Rule(
            #"(?<![A-Za-z0-9_])(\#(sensitiveKey)["']?\s*[:=]\s*")((?:\\.|[^"\\\r\n]){6,})(")"#,
            template: "$1[REDACTED]$3",
            options: [.caseInsensitive],
            anyOf: [":", "="]
        ),
        Rule(
            #"(?<![A-Za-z0-9_])(\#(sensitiveKey)["']?\s*[:=]\s*')([^'\r\n]{6,})(')"#,
            template: "$1[REDACTED]$3",
            options: [.caseInsensitive],
            anyOf: [":", "="]
        ),
        Rule(
            #"(?<![A-Za-z0-9_])(\#(sensitiveKey)\\"\s*[:=]\s*\\")([^"\\\r\n]{6,})(\\")"#,
            template: "$1[REDACTED]$3",
            options: [.caseInsensitive],
            anyOf: [":", "="]
        ),
        Rule(
            #"(?<![A-Za-z0-9_])(\#(sensitiveKey)["']?\s*[:=]\s*)([^\s"',;}{]{6,})"#,
            template: "$1[REDACTED]",
            options: [.caseInsensitive],
            anyOf: [":", "="]
        ),
    ].compactMap(\.self)

    package static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var output = text
        for rule in rules where rule.shouldRun(on: output) {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = rule.regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: rule.template)
        }
        return output
    }

    package static func redact(_ text: String?) -> String? {
        text.map(redact)
    }

    package static func redact(_ values: [String]) -> [String] {
        values.map(redact)
    }

    package static func redact(_ context: VoiceInputContextSnapshot) -> VoiceInputContextSnapshot {
        VoiceInputContextSnapshot(
            paneMetadata: redact(context.paneMetadata),
            terminalText: redact(context.terminalText),
            inputDraft: redact(context.inputDraft),
            vocabularyHints: redact(context.vocabularyHints)
        )
    }

    package static func redact(_ transcription: VoiceInputDebugReport.Transcription) -> VoiceInputDebugReport.Transcription {
        VoiceInputDebugReport.Transcription(
            original: redact(transcription.original),
            primary: redact(transcription.primary),
            live: redact(transcription.live),
            alternatives: redact(transcription.alternatives),
            usedLiveFallback: transcription.usedLiveFallback
        )
    }

    package static func redact(_ correction: VoiceCorrectionResult) -> VoiceCorrectionResult {
        VoiceCorrectionResult(
            text: redact(correction.text),
            outcome: correction.outcome,
            modelID: correction.modelID,
            didFallback: correction.didFallback,
            rejectionReason: correction.rejectionReason,
            unavailableReason: redact(correction.unavailableReason)
        )
    }
}

/// In-memory evidence for one completed recording; encoded only on an explicit debug copy.
package struct VoiceInputDebugReport: Encodable, Equatable, Sendable {
    package struct Transcription: Encodable, Equatable, Sendable {
        package let original: String
        package let primary: String
        package let live: String
        package let alternatives: [String]
        package let usedLiveFallback: Bool
    }

    package let diagnosticID: String
    package let localeIdentifier: String
    package let transcription: Transcription
    package let context: VoiceInputContextSnapshot
    package let contextualTerms: [String]
    package let correction: VoiceCorrectionResult
    package let insertedText: String
    package let recognitionFallbackError: String?

    package init(
        recognition: VoiceRecognitionResult, context: VoiceInputContextSnapshot?,
        contextualTerms: [String], correction: VoiceCorrectionResult, insertedText: String
    ) {
        self.diagnosticID = recognition.diagnosticID
        self.localeIdentifier = recognition.localeIdentifier
        self.transcription = Transcription(
            original: recognition.bestAvailableTranscript,
            primary: recognition.primaryTranscript, live: recognition.liveTranscript,
            alternatives: recognition.alternativeTranscripts,
            usedLiveFallback: recognition.prefersLiveTranscript
        )
        self.context = context ?? .init()
        self.contextualTerms = contextualTerms
        self.correction = correction
        self.insertedText = insertedText
        self.recognitionFallbackError = recognition.accurateFallbackError
    }

    package func redacted() -> Self {
        Self(
            diagnosticID: diagnosticID,
            localeIdentifier: localeIdentifier,
            transcription: VoiceInputDebugRedactor.redact(transcription),
            context: VoiceInputDebugRedactor.redact(context),
            contextualTerms: VoiceInputDebugRedactor.redact(contextualTerms),
            correction: VoiceInputDebugRedactor.redact(correction),
            insertedText: VoiceInputDebugRedactor.redact(insertedText),
            recognitionFallbackError: VoiceInputDebugRedactor.redact(recognitionFallbackError)
        )
    }

    private init(
        diagnosticID: String,
        localeIdentifier: String,
        transcription: Transcription,
        context: VoiceInputContextSnapshot,
        contextualTerms: [String],
        correction: VoiceCorrectionResult,
        insertedText: String,
        recognitionFallbackError: String?
    ) {
        self.diagnosticID = diagnosticID
        self.localeIdentifier = localeIdentifier
        self.transcription = transcription
        self.context = context
        self.contextualTerms = contextualTerms
        self.correction = correction
        self.insertedText = insertedText
        self.recognitionFallbackError = recognitionFallbackError
    }

    package func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(redacted())
        guard let text = String(bytes: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }
}

/// Single JSONL record written locally when Debug Mode is enabled.
/// Construction stays lightweight on `@MainActor`; redaction always runs during
/// serialization (on the background FIFO write queue) so persisted logs and exports
/// share identical protection without blocking the main thread.
public struct VoiceInputDebugLogEntry: Encodable, Equatable, Sendable {
    public enum Event: String, Encodable, Equatable, Sendable {
        case completed
        case deliveryRejected
        case failed
    }

    public static let currentSchemaVersion = 1

    package let schemaVersion: Int
    package let timestamp: String
    package let platform: String
    package let diagnosticID: String
    package let localeIdentifier: String
    package let event: Event
    package let delivered: Bool
    package let failureReason: String?
    package let recognitionFallbackError: String?
    package let stageTimingsMs: [String: Int]
    package let transcription: VoiceInputDebugReport.Transcription?
    package let context: VoiceInputContextSnapshot
    package let contextualTerms: [String]
    package let correction: VoiceCorrectionResult?
    package let insertedText: String

    package static var currentPlatform: String {
        #if os(iOS)
            "iOS"
        #elseif os(macOS)
            "macOS"
        #else
            "unknown"
        #endif
    }

    package init(
        report: VoiceInputDebugReport,
        delivered: Bool,
        failureReason: String? = nil,
        stageTimingsMs: [String: Int] = [:],
        timestamp: Date = Date(),
        platform: String = VoiceInputDebugLogEntry.currentPlatform
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.timestamp = timestamp.ISO8601Format()
        self.platform = platform
        self.diagnosticID = report.diagnosticID
        self.localeIdentifier = report.localeIdentifier
        self.event = delivered ? .completed : .deliveryRejected
        self.delivered = delivered
        self.failureReason = failureReason
        self.recognitionFallbackError = report.recognitionFallbackError
        self.stageTimingsMs = stageTimingsMs
        self.transcription = report.transcription
        self.context = report.context
        self.contextualTerms = report.contextualTerms
        self.correction = report.correction
        self.insertedText = report.insertedText
    }

    package init(
        failedDiagnosticID: String,
        localeIdentifier: String,
        failureReason: String,
        context: VoiceInputContextSnapshot?,
        contextualTerms: [String],
        stageTimingsMs: [String: Int] = [:],
        timestamp: Date = Date(),
        platform: String = VoiceInputDebugLogEntry.currentPlatform
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.timestamp = timestamp.ISO8601Format()
        self.platform = platform
        self.diagnosticID = failedDiagnosticID
        self.localeIdentifier = localeIdentifier
        self.event = .failed
        self.delivered = false
        self.failureReason = failureReason
        self.recognitionFallbackError = nil
        self.stageTimingsMs = stageTimingsMs
        self.transcription = nil
        self.context = context ?? .init()
        self.contextualTerms = contextualTerms
        self.correction = nil
        self.insertedText = ""
    }

    private struct EncodedPayload: Encodable {
        package let schemaVersion: Int
        package let timestamp: String
        package let platform: String
        package let diagnosticID: String
        package let localeIdentifier: String
        package let event: Event
        package let delivered: Bool
        package let failureReason: String?
        package let recognitionFallbackError: String?
        package let stageTimingsMs: [String: Int]
        package let transcription: VoiceInputDebugReport.Transcription?
        package let context: VoiceInputContextSnapshot
        package let contextualTerms: [String]
        package let correction: VoiceCorrectionResult?
        package let insertedText: String
    }

    public func encode(to encoder: any Encoder) throws {
        let payload = EncodedPayload(
            schemaVersion: schemaVersion,
            timestamp: timestamp,
            platform: platform,
            diagnosticID: diagnosticID,
            localeIdentifier: localeIdentifier,
            event: event,
            delivered: delivered,
            failureReason: VoiceInputDebugRedactor.redact(failureReason),
            recognitionFallbackError: VoiceInputDebugRedactor.redact(recognitionFallbackError),
            stageTimingsMs: stageTimingsMs,
            transcription: transcription.map(VoiceInputDebugRedactor.redact),
            context: VoiceInputDebugRedactor.redact(context),
            contextualTerms: VoiceInputDebugRedactor.redact(contextualTerms),
            correction: correction.map(VoiceInputDebugRedactor.redact),
            insertedText: VoiceInputDebugRedactor.redact(insertedText)
        )
        try payload.encode(to: encoder)
    }

    package func jsonLineData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

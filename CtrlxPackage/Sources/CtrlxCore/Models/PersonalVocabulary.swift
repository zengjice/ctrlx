import Foundation

/// An explicitly collected batch. Agents propose spellings; the Host owns merging.
public struct VocabularyCollection: Codable, Equatable, Sendable {
    public struct Word: Codable, Equatable, Sendable {
        public var term: String
        public var originalTerms: [String]
        public var aliases: [String]

        public init(term: String, originalTerms: [String], aliases: [String] = []) {
            self.term = term
            self.originalTerms = originalTerms
            self.aliases = aliases
        }
    }

    public enum Kind: String, Codable, Sendable {
        case explicitCollection
        case confirmedCorrection
        case acceptanceTest
    }

    public var sourceID: String
    public var kind: Kind
    /// Nil means global; otherwise an absolute project directory and its descendants.
    public var projectDirectory: String?
    public var words: [Word]

    public init(sourceID: String, kind: Kind, projectDirectory: String? = nil, words: [Word]) {
        self.sourceID = sourceID
        self.kind = kind
        self.projectDirectory = projectDirectory
        self.words = words
    }
}

public struct PersonalVocabulary: Codable, Equatable, Sendable {
    public struct Source: Codable, Equatable, Sendable {
        public var id: String
        public var kind: VocabularyCollection.Kind
        public var originalTerms: [String]
    }

    public struct Entry: Codable, Equatable, Sendable {
        public var term: String
        public var aliases: [String]
        public var projectDirectory: String?
        public var sources: [Source]
    }

    public private(set) var version = 1
    public private(set) var entries: [Entry] = []
    public static let maximumFileBytes = 512 * 1_024

    public init() { }

    public func merging(_ batch: VocabularyCollection) throws -> Self {
        try Self.validate(batch.sourceID, maximum: 128)
        guard (1...64).contains(batch.words.count) else { throw VocabularyError("Collect 1–64 words at a time.") }
        let directory = try Self.directory(batch.projectDirectory)
        var result = self
        for word in batch.words {
            try Self.validate(word.term)
            guard (1...16).contains(word.originalTerms.count), word.aliases.count <= 8 else {
                throw VocabularyError("Each word needs 1–16 original spellings and at most 8 aliases.")
            }
            try (word.originalTerms + word.aliases).forEach { try Self.validate($0) }
            let index = result.entries.firstIndex { $0.projectDirectory == directory && Self.key($0.term) == Self.key(word.term) }
            var entry = index.map { result.entries[$0] } ?? Entry(term: word.term, aliases: [], projectDirectory: directory, sources: [])
            entry.aliases = Self.unique(entry.aliases + word.aliases).filter { Self.key($0) != Self.key(entry.term) }
            if let source = entry.sources.firstIndex(where: { $0.id == batch.sourceID }) {
                guard entry.sources[source].kind == batch.kind else { throw VocabularyError("This source ID already has a different collection kind.") }
                entry.sources[source].originalTerms = Self.exactUnique(entry.sources[source].originalTerms + word.originalTerms)
            } else {
                entry.sources.append(.init(id: batch.sourceID, kind: batch.kind, originalTerms: Self.exactUnique(word.originalTerms)))
            }
            guard entry.aliases.count <= 8, entry.sources.count <= 32, entry.sources.allSatisfy({ $0.originalTerms.count <= 32 }) else {
                throw VocabularyError("This word has reached its alias or source limit.")
            }
            if let index {
                result.entries[index] = entry
            } else {
                result.entries.append(entry)
            }
        }
        try result.validate()
        return result
    }

    public func validate() throws {
        guard version == 1, entries.count <= 512 else { throw VocabularyError("Unsupported vocabulary version or more than 512 words.") }
        var targets: [String: String] = [:]
        for entry in entries {
            try Self.validate(entry.term)
            guard
                try Self.directory(entry.projectDirectory) == entry.projectDirectory,
                entry.aliases.count <= 8, (1...32).contains(entry.sources.count),
                Set(entry.sources.map(\.id)).count == entry.sources.count else { throw VocabularyError("Invalid vocabulary entry.") }
            for spelling in [entry.term] + entry.aliases {
                try Self.validate(spelling)
                let key = (entry.projectDirectory ?? "") + "\n" + Self.key(spelling)
                guard targets[key] == nil else { throw VocabularyError("A spelling belongs to more than one word in this project: \(spelling)") }
                targets[key] = entry.term
            }
            for source in entry.sources {
                try Self.validate(source.id, maximum: 128)
                guard (1...32).contains(source.originalTerms.count) else { throw VocabularyError("Invalid original spellings.") }
                try source.originalTerms.forEach { try Self.validate($0) }
            }
        }
        guard try JSONEncoder().encode(self).count <= Self.maximumFileBytes else { throw VocabularyError("The vocabulary exceeds 512 KiB.") }
    }

    package static func key(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func validate(_ text: String, maximum: Int = 64) throws {
        guard
            (1...maximum).contains(text.count), text.utf8.count <= maximum * 4,
            text == text.trimmingCharacters(in: .whitespacesAndNewlines),
            !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) else {
            throw VocabularyError("Use nonblank, single-line spellings up to \(maximum) characters.")
        }
    }

    private static func directory(_ path: String?) throws -> String? {
        guard let path else { return nil }
        guard path.hasPrefix("/"), path.utf8.count <= 4_096, !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw VocabularyError("Project scope must be an absolute directory.")
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert(key($0)).inserted }
    }

    private static func exactUnique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}

public struct VocabularyError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

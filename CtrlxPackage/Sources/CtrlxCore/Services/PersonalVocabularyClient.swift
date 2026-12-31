import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
public struct PersonalVocabularyClient: Sendable {
    public var read: @Sendable () async throws -> PersonalVocabulary = { .init() }
    public var apply: @Sendable (_ collection: VocabularyCollection) async throws -> PersonalVocabulary
}

extension PersonalVocabularyClient: DependencyKey {
    public static let testValue = Self(read: { .init() }, apply: { _ in throw VocabularyError("Vocabulary updates are unavailable.") })
    public static let liveValue: Self = {
        #if os(macOS)
            let arguments = CommandLine.arguments
            let root = arguments.firstIndex(of: "--ctrlx-state-root").flatMap { index -> URL? in
                guard index + 1 < arguments.count, !arguments[index + 1].isEmpty else { return nil }
                return URL(fileURLWithPath: arguments[index + 1], isDirectory: true).deletingLastPathComponent()
            } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ctrlx", isDirectory: true)
            let url = root.appendingPathComponent("agents/main/vocabulary.json")
        #else
            let url = URL.applicationSupportDirectory.appendingPathComponent("vocabulary.json")
        #endif
        return fileBacked(url: url)
    }()

    public static func fileBacked(url: URL) -> Self {
        let store = PersonalVocabularyStore(url: url)
        return Self(read: { try await store.read() }, apply: { try await store.apply($0) })
    }
}

/// One serialized reader/writer; reads see either the previous or the complete update.
private actor PersonalVocabularyStore {
    package let url: URL
    package init(url: URL) {
        self.url = url
    }

    package func read() throws -> PersonalVocabulary {
        guard FileManager.default.fileExists(atPath: url.path) else { return .init() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: PersonalVocabulary.maximumFileBytes + 1) ?? Data()
        guard data.count <= PersonalVocabulary.maximumFileBytes else { throw VocabularyError("The vocabulary exceeds 512 KiB.") }
        let result = try JSONDecoder().decode(PersonalVocabulary.self, from: data)
        try result.validate()
        return result
    }

    package func apply(_ collection: VocabularyCollection) throws -> PersonalVocabulary {
        let previous = try read()
        let result = try previous.merging(collection)
        guard result != previous else { return previous }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(result)
        guard data.count <= PersonalVocabulary.maximumFileBytes else { throw VocabularyError("The vocabulary exceeds 512 KiB.") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
            try data.write(to: url, options: .atomic)
        #endif
        return result
    }
}

import Foundation

/// Keep ownership until asynchronous audio cleanup has finished, including a
/// cancelled preparation. A second window must not overlap the old recorder.
@MainActor
final package class VoiceInputRecordingOwnership {
    package static let shared = VoiceInputRecordingOwnership()
    private var owner: UUID?

    package init() { }

    package func acquire() -> UUID? {
        guard owner == nil else { return nil }
        let id = UUID()
        owner = id
        return id
    }

    package func release(_ id: UUID) {
        guard owner == id else { return }
        owner = nil
    }
}

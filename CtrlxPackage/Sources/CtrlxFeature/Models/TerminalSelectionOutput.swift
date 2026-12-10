import Foundation

/// Holds ordered output while a user selects the displayed terminal text.
struct TerminalSelectionOutput {
    static let maximumBytes = 1_048_576
    private(set) var data = Data()

    mutating func append(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard bytes.count <= Self.maximumBytes - data.count else { return false }
        data.append(contentsOf: bytes)
        return true
    }

    mutating func take() -> Data {
        let result = data
        data = Data()
        return result
    }
}

import Foundation

/// A one-use pairing invitation. Its expiry limits redemption, not a completed pairing.
public enum ReviewInvitation {
    public static let tokenLength = 64
    public static let lifetime: TimeInterval = 30 * 24 * 60 * 60

    public static func token(from raw: String?) -> String? {
        guard let raw else { return nil }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            token.utf8.count == tokenLength,
            token.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { return nil }
        return token.uppercased()
    }
}

import Foundation
@testable import AntigravityPluginCore

/// Frozen agy step-format-0 records: 1.5.31 inconclusive review and private
/// 1.5.32 Ask/force-ask controls. Replies are removed and waiting status (9) is
/// restored from recorded transitions. IDs/commands are replaced; no account data.
enum AntigravityNativePermissionFixtures {
    static let inconclusiveReason = "the auto-run safety check did not reach a decision"
    static let command = "printf fixture-approved > permission-proof.txt; touch fixture-marker.txt"
    static let lines = ["Reason: the auto-run safety check did not reach a decision", "Requesting permission for:", "  " + command, "Run this command?", "> 1. Yes, run command", "2. Allow conversation", "3. Always allow", "4. No, cancel", "↑/↓ Navigate"]
    static let conversationID = "00000000-0000-0000-0000-000000000001"
    static let callID = "native-call"
    static let reviewedCommand = "git -C /private/fixture/SwiftTerm push fork main"
    static let reviewedReason = "Pushing to the `main` branch on remote `fork` updates the remote default branch and publishes GitHub Pages."
    static let reviewedLines = lines.map {
        $0 == "Reason: " + inconclusiveReason ? "Reason: " + reviewedReason : $0 == "  " + command ? "  " + reviewedCommand : $0
    }

    static let wrappedReviewedLines = [
        "Reason: Pushing to the `main` branch on remote `fork`",
        "updates the remote default branch and publishes GitHub Pages.",
        "Requesting permission for:",
        "  git -C /private/fixture/Swift",
        "Term push fork main",
    ] + Array(reviewedLines.dropFirst(3))
    static let agy16WrappedReviewedLines = [
        "Reason: Pushing to the `main` branch on remote `fork`",
        "        updates the remote default branch and publishes GitHub Pages.",
        "Requesting permission for:",
        "   git -C /private/fixture/Swift",
        "Term push fork main",
    ] + Array(reviewedLines.dropFirst(3))
    static let agy16FullCommandLines = [
        "Reason: " + reviewedReason,
        "Requesting permission for:",
        "   git push fork main",
        "",
        "Full command:",
        "   " + reviewedCommand,
    ] + Array(reviewedLines.dropFirst(3))
    // Captured reasoned auto-review projected to the verifier's fields, with
    // IDs/command/reason sanitized and pending status restored. Never executed.
    static let reviewed = "CIQBIAkqkQIiXgoLbmF0aXZlLWNhbGwSC3J1bl9jb21tYW5kGkJ7IkNvbW1hbmRMaW5lIjoiZ2l0IC1DIC9wcml2YXRlL2ZpeHR1cmUvU3dpZnRUZXJtIHB1c2ggZm9yayBtYWluIn2iASgQAiIkMDAwMDAwMDAtMDAwMC0wMDAwLTAwMDAtMDAwMDAwMDAwMDAxkgIOIgxhdXRvX2FwcHJvdmWSAnIiA2FzayprUHVzaGluZyB0byB0aGUgYG1haW5gIGJyYW5jaCBvbiByZW1vdGUgYGZvcmtgIHVwZGF0ZXMgdGhlIHJlbW90ZSBkZWZhdWx0IGJyYW5jaCBhbmQgcHVibGlzaGVzIEdpdEh1YiBQYWdlcy6aCbUBCrIBqgGuAQo7Cgdjb21tYW5kEjBnaXQgLUMgL3ByaXZhdGUvZml4dHVyZS9Td2lmdFRlcm0gcHVzaCBmb3JrIG1haW4ia1B1c2hpbmcgdG8gdGhlIGBtYWluYCBicmFuY2ggb24gcmVtb3RlIGBmb3JrYCB1cGRhdGVzIHRoZSByZW1vdGUgZGVmYXVsdCBicmFuY2ggYW5kIHB1Ymxpc2hlcyBHaXRIdWIgUGFnZXMuMgIIBQ=="
    static let inconclusive = "CIQBIAkq8QEidwoLbmF0aXZlLWNhbGwSC3J1bl9jb21tYW5kGlt7IkNvbW1hbmRMaW5lIjogInByaW50ZiBmaXh0dXJlLWFwcHJvdmVkID4gcGVybWlzc2lvbi1wcm9vZi50eHQ7IHRvdWNoIGZpeHR1cmUtbWFya2VyLnR4dCJ9ogEoEAIiJDAwMDAwMDAwLTAwMDAtMDAwMC0wMDAwLTAwMDAwMDAwMDAwMZICDiIMYXV0b19hcHByb3ZlkgI5IgNhc2sqMnRoZSBhdXRvLXJ1biBzYWZldHkgY2hlY2sgZGlkIG5vdCByZWFjaCBhIGRlY2lzaW9umgm5AQq2AaoBsgEKUwoHY29tbWFuZBJIcHJpbnRmIGZpeHR1cmUtYXBwcm92ZWQgPiBwZXJtaXNzaW9uLXByb29mLnR4dDsgdG91Y2ggZml4dHVyZS1tYXJrZXIudHh0EgZwcmludGYYASIydGhlIGF1dG8tcnVuIHNhZmV0eSBjaGVjayBkaWQgbm90IHJlYWNoIGEgZGVjaXNpb24qFFdyaXRlIHByaXZhdGUgbWFya2VyMgIIBToDenNo"
    static let explicitAsk = "CIQBIAkqtQEidwoLbmF0aXZlLWNhbGwSC3J1bl9jb21tYW5kGlt7IkNvbW1hbmRMaW5lIjogInByaW50ZiBmaXh0dXJlLWFwcHJvdmVkID4gcGVybWlzc2lvbi1wcm9vZi50eHQ7IHRvdWNoIGZpeHR1cmUtbWFya2VyLnR4dCJ9ogEoEAIiJDAwMDAwMDAwLTAwMDAtMDAwMC0wMDAwLTAwMDAwMDAwMDAwMZICDiIMYXV0b19hcHByb3ZlmgmRAQqOAaoBigEKUwoHY29tbWFuZBJIcHJpbnRmIGZpeHR1cmUtYXBwcm92ZWQgPiBwZXJtaXNzaW9uLXByb29mLnR4dDsgdG91Y2ggZml4dHVyZS1tYXJrZXIudHh0EgZwcmludGYYASoUV3JpdGUgcHJpdmF0ZSBtYXJrZXIyDggBEgpjb21tYW5kKCopOgN6c2g="
    static let forceAsk = "CIQBIAkq5gEidwoLbmF0aXZlLWNhbGwSC3J1bl9jb21tYW5kGlt7IkNvbW1hbmRMaW5lIjogInByaW50ZiBmaXh0dXJlLWFwcHJvdmVkID4gcGVybWlzc2lvbi1wcm9vZi50eHQ7IHRvdWNoIGZpeHR1cmUtbWFya2VyLnR4dCJ9ogEoEAIiJDAwMDAwMDAwLTAwMDAtMDAwMC0wMDAwLTAwMDAwMDAwMDAwMZICPyIJZm9yY2VfYXNrKjJ0aGUgYXV0by1ydW4gc2FmZXR5IGNoZWNrIGRpZCBub3QgcmVhY2ggYSBkZWNpc2lvbpoJ5QEK4gGqAd4BClMKB2NvbW1hbmQSSHByaW50ZiBmaXh0dXJlLWFwcHJvdmVkID4gcGVybWlzc2lvbi1wcm9vZi50eHQ7IHRvdWNoIGZpeHR1cmUtbWFya2VyLnR4dBgCIjJ0aGUgYXV0by1ydW4gc2FmZXR5IGNoZWNrIGRpZCBub3QgcmVhY2ggYSBkZWNpc2lvbioUV3JpdGUgcHJpdmF0ZSBtYXJrZXIyNggGEjJ0aGUgYXV0by1ydW4gc2FmZXR5IGNoZWNrIGRpZCBub3QgcmVhY2ggYSBkZWNpc2lvbjoDenNo"
    static let hookAsk = "CIQBIAkq4AEidwoLbmF0aXZlLWNhbGwSC3J1bl9jb21tYW5kGlt7IkNvbW1hbmRMaW5lIjogInByaW50ZiBmaXh0dXJlLWFwcHJvdmVkID4gcGVybWlzc2lvbi1wcm9vZi50eHQ7IHRvdWNoIGZpeHR1cmUtbWFya2VyLnR4dCJ9ogEoEAIiJDAwMDAwMDAwLTAwMDAtMDAwMC0wMDAwLTAwMDAwMDAwMDAwMZICOSIDYXNrKjJ0aGUgYXV0by1ydW4gc2FmZXR5IGNoZWNrIGRpZCBub3QgcmVhY2ggYSBkZWNpc2lvbpoJxQEKwgGqAb4BClMKB2NvbW1hbmQSSHByaW50ZiBmaXh0dXJlLWFwcHJvdmVkID4gcGVybWlzc2lvbi1wcm9vZi50eHQ7IHRvdWNoIGZpeHR1cmUtbWFya2VyLnR4dBIGcHJpbnRmGAEiMnRoZSBhdXRvLXJ1biBzYWZldHkgY2hlY2sgZGlkIG5vdCByZWFjaCBhIGRlY2lzaW9uKhRXcml0ZSBwcml2YXRlIG1hcmtlcjIOCAISCmNvbW1hbmQoKik6A3pzaA=="
    static let answered = "CIQBIAkq8QEidwoLbmF0aXZlLWNhbGwSC3J1bl9jb21tYW5kGlt7IkNvbW1hbmRMaW5lIjogInByaW50ZiBmaXh0dXJlLWFwcHJvdmVkID4gcGVybWlzc2lvbi1wcm9vZi50eHQ7IHRvdWNoIGZpeHR1cmUtbWFya2VyLnR4dCJ9ogEoEAIiJDAwMDAwMDAwLTAwMDAtMDAwMC0wMDAwLTAwMDAwMDAwMDAwMZICDiIMYXV0b19hcHByb3ZlkgI5IgNhc2sqMnRoZSBhdXRvLXJ1biBzYWZldHkgY2hlY2sgZGlkIG5vdCByZWFjaCBhIGRlY2lzaW9umgm7AQq2AaoBsgEKUwoHY29tbWFuZBJIcHJpbnRmIGZpeHR1cmUtYXBwcm92ZWQgPiBwZXJtaXNzaW9uLXByb29mLnR4dDsgdG91Y2ggZml4dHVyZS1tYXJrZXIudHh0EgZwcmludGYYASIydGhlIGF1dG8tcnVuIHNhZmV0eSBjaGVjayBkaWQgbm90IHJlYWNoIGEgZGVjaXNpb24qFFdyaXRlIHByaXZhdGUgbWFya2VyMgIIBToDenNoEgA="

    /// Re-encodes a frozen legacy `completed_interactions` (147) fixture into the live
    /// `agy 1.6.4` pending step layout (`requested_interaction` = field 56, field 147 absent).
    static func liveRequestedInteraction(from base64: String) -> Data? {
        guard
            let legacy = Data(base64Encoded: base64),
            let fields = AntigravityNativeFields(legacy),
            let request = fields.message(147)?.single(1) else { return nil }
        return replacingField147(in: legacy, with: encodeLengthDelimited(field: 56, payload: request))
    }

    /// Re-encodes a frozen legacy fixture into a live `field 56` pending step whose
    /// `PermissionInteractionSpec` carries a custom command resource and optional reason.
    static func liveRequestedCommandInteraction(from base64: String, command: String, reason: String?) -> Data? {
        guard let legacy = Data(base64Encoded: base64) else { return nil }
        let resource = encodeLengthDelimited(field: 1, payload: Data("command".utf8))
            + encodeLengthDelimited(field: 2, payload: Data(command.utf8))
        var spec = encodeLengthDelimited(field: 1, payload: resource)
        if let reason {
            spec.append(encodeLengthDelimited(field: 4, payload: Data(reason.utf8)))
        }
        let interaction = encodeLengthDelimited(field: 21, payload: spec)
        return replacingField147(in: legacy, with: encodeLengthDelimited(field: 56, payload: interaction))
    }

    static func encodeLengthDelimited(field: Int, payload: Data) -> Data {
        var out = encodeVarint(UInt64((field << 3) | 2))
        out.append(encodeVarint(UInt64(payload.count)))
        out.append(payload)
        return out
    }

    private static func replacingField147(in data: Data, with replacement: Data) -> Data? {
        let bytes = Array(data)
        var index = 0
        var out = Data()
        var replaced = false
        func readVarint() -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard index < bytes.count else { return nil }
                let byte = bytes[index]
                index += 1
                guard shift < 63 || byte <= 1 else { return nil }
                value |= UInt64(byte & 127) << shift
                if byte < 128 {
                    return value
                }
            }
            return nil
        }
        while index < bytes.count {
            let start = index
            guard let tag = readVarint(), tag >> 3 > 0 else { return nil }
            let field = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                guard readVarint() != nil else { return nil }
            case 2:
                guard let count = readVarint(), count <= UInt64(bytes.count - index) else { return nil }
                index += Int(count)
            case 1:
                guard index + 8 <= bytes.count else { return nil }
                index += 8
            case 5:
                guard index + 4 <= bytes.count else { return nil }
                index += 4
            default:
                return nil
            }
            if field == 147 {
                out.append(replacement)
                replaced = true
            } else {
                out.append(contentsOf: bytes[start..<index])
            }
        }
        return replaced ? out : nil
    }

    private static func encodeVarint(_ value: UInt64) -> Data {
        var remaining = value
        var out = Data()
        repeat {
            var byte = UInt8(remaining & 0x7F)
            remaining >>= 7
            if remaining != 0 {
                byte |= 0x80
            }
            out.append(byte)
        } while remaining != 0
        return out
    }
}

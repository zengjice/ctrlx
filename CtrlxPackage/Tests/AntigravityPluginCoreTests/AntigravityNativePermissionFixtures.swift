import Foundation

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
}

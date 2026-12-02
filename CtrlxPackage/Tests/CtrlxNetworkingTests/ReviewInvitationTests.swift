import Foundation
import Testing
@testable import CtrlxNetworking

@Suite("Review invitation wire format")
struct ReviewInvitationWireTests {
    @Test("Tokens normalize pasted ASCII hex and reject truncated or non-token text")
    func tokenFormat() {
        let token = String(repeating: "AB12", count: 16)
        #expect(ReviewInvitation.token(from: " \n" + token.lowercased() + "\n") == token)
        for invalid in ["ABCDEF", token + "0", String(token.dropLast()), String(repeating: "G", count: 64), "https://example.com/" + token] {
            #expect(ReviewInvitation.token(from: invalid) == nil)
        }
        #expect(ReviewInvitation.token(from: nil) == nil)
    }

    @Test("New expiry is optional for existing Relay registration responses")
    func backwardsCompatibility() throws {
        let old = Data(#"{"pairId":"old","relayCredential":"host"}"#.utf8)
        #expect(try JSONDecoder().decode(RegistrationInfo.self, from: old).expiresAt == nil)
        let info = RegistrationInfo(pairId: "new", relayCredential: "host", expiresAt: Date(timeIntervalSince1970: 1_900_000_000))
        #expect(try JSONDecoder().decode(RegistrationInfo.self, from: JSONEncoder().encode(info)) == info)
    }
}

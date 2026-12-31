@testable import CtrlxCore
import Foundation
import Testing
@testable import CtrlxServerCore

struct AntigravityAuthenticationSettingsTests {
    @Test("Existing sidecar configurations retain native authentication by default")
    func defaultsAndRoundtrip() throws {
        #expect(SidecarPluginSettings.decode(from: Data("{}".utf8)).nativeAuthentication.isEmpty)
        let settings = SidecarPluginSettings(nativeMode: "plan", nativeAgent: "developer", nativeAuthentication: "gemini")
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(SidecarPluginSettings.self, from: data) == settings)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["native_authentication"] as? String == "gemini")
        #expect(object["apiKey"] == nil)
        #expect(object["GEMINI_API_KEY"] == nil)
    }
}

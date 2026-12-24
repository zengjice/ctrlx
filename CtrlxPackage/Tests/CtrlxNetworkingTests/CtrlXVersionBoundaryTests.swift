import Testing
@testable import CtrlxNetworking

@Suite("CtrlX protocol boundary")
struct CtrlXVersionBoundaryTests {
    @Test("CtrlX 3.1.51 minimum version gate rejects 3.1.50 and older peers on both sides")
    func minimumVersions() {
        #expect(VersionCompatibility.defaultMinRequiredHostVersion == "3.1.51")
        #expect(VersionCompatibility.defaultMinRequiredViewerVersion == "3.1.51")
        #expect(!VersionCompatibility.isCompatible(version: "2.7", minimum: VersionCompatibility.defaultMinRequiredHostVersion))
        #expect(!VersionCompatibility.isCompatible(version: "3.1.50", minimum: VersionCompatibility.defaultMinRequiredHostVersion))
        #expect(VersionCompatibility.isCompatible(version: "3.1.51", minimum: VersionCompatibility.defaultMinRequiredHostVersion))
        #expect(VersionCompatibility.isCompatible(version: "3.1.52", minimum: VersionCompatibility.defaultMinRequiredHostVersion))

        let previousApp = VersionCompatibility.appVersionOverride
        let previousMin = VersionCompatibility.minRequiredPartnerVersionOverride
        VersionCompatibility.appVersionOverride = "3.1.53"
        VersionCompatibility.minRequiredPartnerVersionOverride = nil
        defer {
            VersionCompatibility.appVersionOverride = previousApp
            VersionCompatibility.minRequiredPartnerVersionOverride = previousMin
        }

        #expect(
            VersionCompatibility.checkCompatibility(
                partnerAppVersion: "3.1.50",
                partnerMinRequiredOurVersion: "3.0",
                partnerRole: .host
            ) == .partnerTooOld(partnerVersion: "3.1.50")
        )
        #expect(
            VersionCompatibility.checkCompatibility(
                partnerAppVersion: "3.1.50",
                partnerMinRequiredOurVersion: "3.0",
                partnerRole: .viewer
            ) == .partnerTooOld(partnerVersion: "3.1.50")
        )
        #expect(
            VersionCompatibility.checkCompatibility(
                partnerAppVersion: "3.1.51",
                partnerMinRequiredOurVersion: "3.1.51",
                partnerRole: .host
            ) == nil
        )
        #expect(
            VersionCompatibility.checkCompatibility(
                partnerAppVersion: "3.1.51",
                partnerMinRequiredOurVersion: "3.1.51",
                partnerRole: .viewer
            ) == nil
        )

        // Reverse direction: a 3.1.50 local build talking to a 3.1.51 peer requiring 3.1.51
        // must surface `.weAreTooOld(required: "3.1.51")` for both Host and Viewer roles.
        VersionCompatibility.appVersionOverride = "3.1.50"
        #expect(
            VersionCompatibility.checkCompatibility(
                partnerAppVersion: "3.1.51",
                partnerMinRequiredOurVersion: "3.1.51",
                partnerRole: .host
            ) == .weAreTooOld(required: "3.1.51")
        )
        #expect(
            VersionCompatibility.checkCompatibility(
                partnerAppVersion: "3.1.51",
                partnerMinRequiredOurVersion: "3.1.51",
                partnerRole: .viewer
            ) == .weAreTooOld(required: "3.1.51")
        )
    }
}

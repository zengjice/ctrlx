import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation
import Testing
@testable import AntigravityPluginCore

struct AntigravityPluginMaintenanceTests {
    private actor Sidecar: PluginCore {
        var status: PluginInstallStatus
        let afterInstall: PluginInstallStatus
        let failInstall: Bool
        var installedRoots: [String?] = []
        var uninstalledRoots: [String?] = []

        init(status: PluginInstallStatus, afterInstall: PluginInstallStatus = .installed(version: "0.1.5"), failInstall: Bool = false) {
            self.status = status
            self.afterInstall = afterInstall
            self.failInstall = failInstall
        }

        func initialize(_: PluginEnv, host _: any PluginHost) { }
        func handleIngress(_: IngressFrame) -> PluginEvent? {
            nil
        }

        func deliverResponse(sessionID _: String, requestID _: String, _: AgentResponse) { }
        func refreshProjects() { }
        func commandForLaunch(projectPath _: String) -> LaunchCommand? {
            nil
        }

        func applySettings(_: Data) -> SettingsResult {
            .applied
        }

        func shutdown() { }
        func installStatus(configRoot _: String?) -> PluginInstallStatus {
            status
        }

        func install(configRoot: String?) throws -> InstallResult {
            installedRoots.append(configRoot)
            if failInstall {
                throw AgentPluginInstallError("Native install failed")
            }
            status = afterInstall
            return .installed(message: "Updated")
        }

        func uninstall(configRoot: String?) {
            uninstalledRoots.append(configRoot)
            status = .notInstalled
        }
    }

    @Test("Updating an old native plugin keeps its configuration root and verifies the new version", arguments: [nil, "/fixture/gemini"] as [String?])
    func update(configRoot: String?) async throws {
        let sidecar = Sidecar(status: .installed(version: "0.1.2"))
        let core = AntigravityPluginCore(sidecar: sidecar, pluginVersion: "0.1.5")
        #expect(try await core.bundledPluginVersion() == "0.1.5")
        #expect(await core.installStatus(configRoot: configRoot) == .installed(version: "0.1.2"))
        #expect(try await core.reinstall(configRoot: configRoot) == .installed(version: "0.1.5"))
        #expect(await sidecar.installedRoots == [configRoot])
        #expect(await sidecar.uninstalledRoots.isEmpty)
        try await core.uninstall(configRoot: configRoot)
        #expect(await sidecar.uninstalledRoots == [configRoot])
        #expect(await core.installStatus(configRoot: configRoot) == .notInstalled)
    }

    @Test("Same-version reinstall refreshes native skills while preserving newer versions", arguments: ["0.1.5", "0.2.0"])
    func current(version: String) async throws {
        let status = PluginInstallStatus.installed(version: version)
        let sidecar = Sidecar(status: status)
        let core = AntigravityPluginCore(sidecar: sidecar, pluginVersion: "0.1.5")
        #expect(try await core.reinstall(configRoot: nil) == status)
        #expect(await sidecar.installedRoots.count == (version == "0.1.5" ? 1 : 0))
    }

    @Test("An absent native plugin can be installed from the same controls")
    func missing() async throws {
        let sidecar = Sidecar(status: .notInstalled)
        let core = AntigravityPluginCore(sidecar: sidecar, pluginVersion: "0.1.5")
        #expect(try await core.reinstall(configRoot: nil) == .installed(version: "0.1.5"))
        #expect(await sidecar.installedRoots.count == 1)
    }

    @Test("Normal install preserves current/newer packages while explicit reinstall refreshes skills", arguments: ["0.1.5", "0.2.0"])
    func installPreservesVersions(_ version: String) async throws {
        let sidecar = Sidecar(status: .installed(version: version))
        let core = AntigravityPluginCore(sidecar: sidecar, pluginVersion: "0.1.5")
        guard case .alreadyInstalled = try await core.install(configRoot: nil) else { Issue.record("Expected unchanged installation")
            return
        }
        #expect(await sidecar.installedRoots.isEmpty)
    }

    @Test("Unknown installed versions are not silently overwritten")
    func unknownInstalledVersion() async throws {
        let sidecar = Sidecar(status: .installed(version: nil))
        let core = AntigravityPluginCore(sidecar: sidecar, pluginVersion: "0.1.5")
        await #expect(throws: AgentPluginInstallError.self) { _ = try await core.reinstall(configRoot: nil) }
        #expect(await sidecar.installedRoots.isEmpty)
    }

    @Test("A failed update does not uninstall the previously installed plugin")
    func failedUpdate() async throws {
        let sidecar = Sidecar(status: .installed(version: "0.1.2"), failInstall: true)
        let core = AntigravityPluginCore(sidecar: sidecar, pluginVersion: "0.1.5")
        await #expect(throws: AgentPluginInstallError.self) { try await core.reinstall(configRoot: nil) }
        #expect(await sidecar.uninstalledRoots.isEmpty)
        #expect(await core.installStatus(configRoot: nil) == .installed(version: "0.1.2"))
    }

    @Test("A successful install command must still confirm the installed native version", arguments: [PluginInstallStatus.installed(version: "0.1.2"), .installed(version: nil), .notInstalled, .checkFailed(message: "Cannot list plugins")])
    func unverifiedInstall(status: PluginInstallStatus) async throws {
        let sidecar = Sidecar(status: .installed(version: "0.1.2"), afterInstall: status)
        let core = AntigravityPluginCore(sidecar: sidecar, pluginVersion: "0.1.5")
        await #expect(throws: AgentPluginInstallError.self) { try await core.reinstall(configRoot: nil) }
    }

    @Test("An unavailable bundled version prevents mutation", arguments: [nil, "unknown"] as [String?])
    func missingBundleVersion(version: String?) async throws {
        let sidecar = Sidecar(status: .notInstalled)
        let core = AntigravityPluginCore(sidecar: sidecar, pluginVersion: version)
        await #expect(throws: AgentPluginInstallError.self) { try await core.reinstall(configRoot: nil) }
        #expect(await sidecar.installedRoots.isEmpty)
    }
}

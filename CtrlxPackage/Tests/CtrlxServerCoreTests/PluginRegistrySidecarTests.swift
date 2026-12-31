#if os(macOS)
    @testable import CtrlxCore
    import CtrlxPluginProtocol
    import Foundation
    import Testing
    @testable import CtrlxServerCore

    @MainActor
    @Suite("PluginRegistry sidecar path")
    struct PluginRegistrySidecarTests {
        @Test("Bundled Antigravity exposes native plugin maintenance using its loaded manifest version")
        func antigravityMaintenance() async throws {
            let registry = PluginRegistry()
            let state = FileManager.default.temporaryDirectory.appendingPathComponent("agy-registry-\(UUID())")
            defer { try? FileManager.default.removeItem(at: state) }
            registry.attachPaths(CtrlxPaths(stateRootOverride: state))
            let core = try #require(registry.makeCore("antigravity") as? any AgentPluginMaintenance)
            let manifest = try #require(registry.manifest("antigravity"))
            #expect(try await core.bundledPluginVersion() == manifest.version)
        }

        @Test("Bundled pi exposes native automation without replacing the sidecar contract")
        func piCapabilitiesAndResources() throws {
            let registry = PluginRegistry()
            let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let state = FileManager.default.temporaryDirectory.appendingPathComponent("pi-registry-\(UUID())")
            defer { try? FileManager.default.removeItem(at: state) }
            registry.attachPaths(CtrlxPaths(stateRootOverride: state))
            let core = try #require(registry.makeCore("pi"))
            #expect(core is any AgentWorkflowProviding)
            #expect(core is any AgentModelProviding)
            #expect(core is any AgentSessionForking)
            #expect(core is any AgentSessionResuming)
            #expect(registry.registeredIDs.contains("pi"))
            #expect(registry.listEntries().first { $0.id == "pi" }?.source == "bundled")
            let bundled = try #require(registry.pluginRoot("pi"))
            for path in ["plugin.json", "bin/sidecar", "pi-bridge/ctrlx.ts"] {
                #expect(try Data(contentsOf: bundled.appendingPathComponent(path)) == Data(contentsOf: repository.appendingPathComponent("plugins/pi/\(path)")))
            }
            let manifest = try #require(registry.manifest("pi"))
            registry.registerSidecar(manifest: manifest, root: repository.appendingPathComponent("plugins/pi"), source: .folder)
            #expect(registry.pluginRoot("pi") == bundled)
            registry.unregisterSidecar("pi")
            #expect(registry.registeredIDs.contains("pi"))
        }

        @Test("registerSidecar makes a SidecarPluginCore and reports its source")
        func makesSidecarCore() throws {
            let root = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("oc-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("bin"),
                withIntermediateDirectories: true
            )
            let exe = root.appendingPathComponent("bin/sidecar")
            try "#!/bin/bash\ncat >/dev/null".write(to: exe, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
            defer { try? FileManager.default.removeItem(at: root) }

            let manifest = PluginManifest(
                schemaVersion: 1,
                id: "sample-sidecar",
                displayName: "Sample Sidecar",
                shortName: "Sample Sidecar",
                version: "1.2.0",
                processNames: ["sample-sidecar"],
                ui: .init(icon: nil, color: "#3a7fcb"),
                runtime: .sidecar,
                sidecar: .init(executable: "bin/sidecar")
            )

            let registry = PluginRegistry()
            registry.attachPaths(CtrlxPaths(stateRootOverride: root.appendingPathComponent("state")))
            registry.registerSidecar(manifest: manifest, root: root, source: .folder)

            let core = registry.makeCore("sample-sidecar")
            #expect(core is SidecarPluginCore)
            #expect(registry.listEntries().first(where: { $0.id == "sample-sidecar" })?.source == "folder")
        }
    }
#endif

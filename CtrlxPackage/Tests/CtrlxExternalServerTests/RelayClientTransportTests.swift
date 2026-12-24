#if os(macOS)
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import DependenciesTestSupport
    import Foundation
    import Testing
    import VaporTesting
    @testable import CtrlxCommon
    @testable import CtrlxExternalServerLib
    @testable import CtrlxServerFeature

    extension EnvSerializedSuites {
        @Suite(
            "Real Host/Viewer transport",
            .serialized,
            .dependency(SecretsService.inMemory()),
            .dependency(RelayCredentials.inMemory()),
            .dependency(PreferencesService.inMemory())
        )
        @MainActor
        struct RelayClientTransportTests {
            @MainActor
            final private class State {
                var directory = "/initial"
                var receivedDirectory = ""
                var bulkRequested = false
                var reads = 0
                var conditionalReads = 0
                var dashboardGate: AsyncStream<Void>?
                var terminal: [UInt8] = []
                var audio: [UInt64] = []
                func snapshot() -> SessionStateMessage {
                    .init(
                        pairId: "",
                        paneStates: Dictionary(uniqueKeysWithValues: (0..<30).map { ("%\($0)", .init(paneId: "%\($0)", sessionName: "fixture")) }),
                        homeDirectory: directory,
                        supportsFileBrowsing: true,
                        supportsFileDownloads: true,
                        supportsDashboard: true
                    )
                }
            }

            @Test("Actual clients negotiate E2EE chunks, prioritize interaction, restore conditional reads/state patches and reconnect")
            func endToEnd() async throws {
                let previousVersion = VersionCompatibility.appVersionOverride
                VersionCompatibility.appVersionOverride = "3.1.51"
                defer { VersionCompatibility.appVersionOverride = previousVersion }
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-peer-transport-\(UUID())")
                defer { try? FileManager.default.removeItem(at: directory) }
                let app = try await Application.make(.testing)
                do {
                    try await configure(app, env: ["RELAY_ACCESS_MODE": "metered", "DATA_DIRECTORY": directory.path])
                    app.http.server.configuration.hostname = "127.0.0.1"
                    app.http.server.configuration.port = 0
                    try await app.server.start()
                    let port = try #require(app.http.server.shared.localAddress?.port)
                    try await exercise(app, url: #require(URL(string: "ws://127.0.0.1:\(port)")))
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                } catch {
                    await app.server.shutdown()
                    try await app.asyncShutdown()
                    throw error
                }
            }

            private func exercise(_ app: Application, url: URL) async throws {
                let ledger = try #require(app.relayAccess)
                let account = try await ledger.createAccount(name: "integration", monthlyBytes: 10_000_000)
                let hostCrypto = E2EEService(keyPair: .generateNew())
                let viewerCrypto = E2EEService(keyPair: .generateNew())
                let hostCredential = try await ledger.register(.init(
                    deviceId: "host",
                    deviceName: "Host",
                    pairingCode: "MIX001",
                    publicKey: hostCrypto.publicKey.base64EncodedString(),
                    publicKeyId: hostCrypto.keyId,
                    username: "fixture"
                ), token: account.key)
                let (pair, viewerCredential) = try await ledger.complete(.init(
                    pairingCode: "MIX001",
                    deviceId: "viewer",
                    deviceName: "Viewer",
                    publicKey: viewerCrypto.publicKey.base64EncodedString(),
                    publicKeyId: viewerCrypto.keyId
                ))
                await app.pairingService.installPair(pair)
                @Dependency(RelayCredentials.self) var credentials
                try await credentials.save(#require(hostCredential.relayCredential), url.absoluteString, pair.id, "host")
                try await credentials.save(#require(viewerCredential.relayCredential), url.absoluteString, pair.id, "viewer")
                let host = ConnectedViewer(pairedViewer: .init(id: pair.id, deviceName: "Viewer", partnerPublicKey: viewerCrypto.publicKey.base64EncodedString(), partnerPublicKeyId: viewerCrypto.keyId), e2eeService: hostCrypto)
                let viewer = ViewerRelayClient()
                let fixture = State()
                let dashboard = DashboardSnapshot(hostID: UUID(), generatedAt: Date(timeIntervalSince1970: 100), timeZoneIdentifier: "UTC")
                let large = Data((0..<FileBrowserLimits.chunkBytes).map { UInt8($0 % 251) })
                host.onSessionStateRequest = { await fixture.snapshot() }
                host.onCommand = { request in
                    switch request.command {
                    case .browseFiles:
                        fixture.bulkRequested = true
                        return .init(commandId: request.id, success: true, fileBrowser: .chunk(.init(path: "/large", revision: "r", offset: 0, data: large)))
                    case .readDashboard:
                        fixture.reads += 1
                        if request.knownResponseID != nil {
                            fixture.conditionalReads += 1
                        }
                        if let gate = fixture.dashboardGate {
                            for await _ in gate {
                                break
                            }
                        }
                        return .init(commandId: request.id, success: true, dashboard: dashboard)
                    default: return .success(for: request.id)
                    }
                }
                viewer.onSessionState = { fixture.receivedDirectory = $0.homeDirectory }
                viewer.registerTerminalStreamHandler(for: "%0") {
                    if case let .dataChunk(chunk) = $0.updateType, let data = chunk.data {
                        fixture.terminal.append(contentsOf: data)
                    }
                }
                do {
                    await host.connect(
                        serverURL: url,
                        deviceId: "host",
                        deviceName: "Host",
                        username: "fixture",
                        publicKey: hostCrypto.publicKey.base64EncodedString(),
                        publicKeyId: hostCrypto.keyId
                    )
                    func connectViewer() async {
                        await viewer.connect(
                            serverURL: url,
                            pairId: pair.id,
                            deviceId: "viewer",
                            deviceName: "Viewer",
                            publicKey: viewerCrypto.publicKey.base64EncodedString(),
                            publicKeyId: viewerCrypto.keyId,
                            e2eeService: viewerCrypto,
                            partnerPublicKey: hostCrypto.publicKey.base64EncodedString(),
                            partnerPublicKeyId: hostCrypto.keyId
                        )
                    }
                    await connectViewer()
                    try await wait { viewer.isHostConnected && host.isViewerConnected && fixture.receivedDirectory == "/initial" }
                    let audioID = UUID()
                    viewer.registerBrowserAudio(audioID) { fixture.audio.append($0.sequence) }
                    let audio = Task {
                        for sequence in UInt64(0)..<8 {
                            await host.sendBrowserAudio(.init(
                                tabID: UUID(),
                                surfaceID: UUID(),
                                controlID: UUID(),
                                streamID: audioID,
                                sequence: sequence,
                                packets: [Data(repeating: 42, count: 480)]
                            ))
                            try? await Task.sleep(for: .milliseconds(40))
                        }
                    }
                    defer { audio.cancel() }
                    let download = Task { try await viewer.sendCommand(BrowseFiles(.download(path: "/large", offset: 0, revision: "r")), paneId: "").get() }
                    try await wait { fixture.bulkRequested }
                    try await Task.sleep(for: .milliseconds(80))

                    let started = ContinuousClock.now
                    let input = try await viewer.sendCommand(CheckRunningProcesses(target: .window("fixture:0")), paneId: "").get()
                    #expect(input.success)
                    let interactionTime = started.duration(to: .now)
                    #expect(interactionTime < .seconds(1))
                    print("Relay mixed-load interaction RTT: \(interactionTime)")
                    for byte in UInt8(0)..<10 {
                        await host.sendTerminalStream(.init(paneId: "%0", updateType: .dataChunk(.init(data: Data([byte])))))
                    }
                    await audio.value
                    try await wait { fixture.audio.count == 8 }
                    #expect(fixture.audio == Array(UInt64(0)..<8))
                    let result = try await download.value
                    guard case let .chunk(chunk) = result.fileBrowser else { Issue.record("Missing file reply")
                        throw RelayTransportError.invalidFrame
                    }
                    #expect(chunk.data == large)
                    try await wait { fixture.terminal.count == 10 }
                    #expect(fixture.terminal == Array(UInt8(0)..<10))
                    for _ in 0..<2 {
                        let result = try await viewer.sendCommand(ReadDashboard(), paneId: "").get()
                        #expect(result.dashboard == dashboard)
                    }
                    #expect(fixture.reads == 2 && fixture.conditionalReads == 1)
                    async let firstRead = viewer.sendCommand(ReadDashboard(), paneId: "")
                    async let secondRead = viewer.sendCommand(ReadDashboard(), paneId: "")
                    let both = await [firstRead, secondRead]
                    for result in both {
                        #expect(try result.get().dashboard == dashboard)
                    }
                    #expect(fixture.reads == 3)
                    #expect(await app.metricsService.transportChunksForwarded > 4)
                    let (gate, releaseRead) = AsyncStream<Void>.makeStream()
                    fixture.dashboardGate = gate
                    let gatedRead = Task { try await viewer.sendCommand(ReadDashboard(), paneId: "").get() }
                    try await wait { fixture.reads == 4 }
                    let hostEpoch = viewer.hostConnectionEpoch
                    fixture.directory = "/refreshed"
                    await app.relayService.notifyConnection(pairId: pair.id, deviceType: .host, connected: true)
                    await app.relayService.notifyConnection(pairId: pair.id, deviceType: .viewer, connected: true)
                    try await wait { fixture.receivedDirectory == "/refreshed" }
                    #expect(viewer.hostConnectionEpoch == hostEpoch)
                    fixture.dashboardGate = nil
                    releaseRead.yield()
                    releaseRead.finish()
                    #expect(try await gatedRead.value.dashboard == dashboard)
                    let refreshedRead = Task { try await viewer.sendCommand(BrowseFiles(.download(path: "/large", offset: 0, revision: "r")), paneId: "").get() }
                    try await Task.sleep(for: .milliseconds(80))
                    await app.relayService.notifyConnection(pairId: pair.id, deviceType: .viewer, connected: true)
                    #expect(try await refreshedRead.value.success)
                    fixture.directory = "/changed"
                    await host.pushSessionState()
                    try await wait { fixture.receivedDirectory == "/changed" }
                    await viewer.disconnect()
                    fixture.directory = "/reconnected"
                    await connectViewer()
                    try await wait { viewer.isHostConnected && fixture.receivedDirectory == "/reconnected" }
                    #expect(try await ledger.status(token: account.key).usedBytes > 0)
                    await viewer.disconnect()
                    await host.disconnect()
                } catch {
                    await viewer.disconnect()
                    await host.disconnect()
                    throw error
                }
            }

            private func wait(_ condition: () -> Bool) async throws {
                let deadline = ContinuousClock.now + .seconds(8)
                while !condition(), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(condition())
            }
        }
    }
#endif

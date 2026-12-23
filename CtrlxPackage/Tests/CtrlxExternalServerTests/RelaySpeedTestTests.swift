#if os(macOS)
    import Clocks
    import CtrlxNetworking
    import Foundation
    import Testing
    import Vapor
    @testable import CtrlxCommon
    @testable import CtrlxExternalServerLib

    @Suite(.serialized, .timeLimit(.minutes(1)))
    struct RelaySpeedTestTests {
        private func credentials(_ token: String? = nil) -> RelayCredentials {
            .init(load: { _, _, _ in token }, save: { _, _, _, _ in }, delete: { _, _, _ in })
        }

        private func withServer(
            configuration: RelaySpeedTestConfiguration = .init(),
            access: RelayAccessService? = nil,
            setup: (Application) throws -> Void = { _ in },
            _ body: (Application, String) async throws -> Void
        ) async throws {
            let app = try await Application.make(.testing)
            app.storage[RelayAccessLimitsKey.self] = try RelayAccessLimits()
            app.storage[RelayAccessStorageKey.self] = access
            do {
                try app.grouped("api").register(collection: RelaySpeedTestController(configuration: configuration))
                try setup(app)
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                let port = try #require(app.http.server.shared.localAddress?.port)
                try await body(app, "ws://127.0.0.1:\(port)")
                await app.server.shutdown()
                try await app.asyncShutdown()
            } catch {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
        }

        @Test("A separate socket measures both directions and all latency samples")
        func actualClientAndRelay() async throws {
            try await withServer { _, server in
                let result = try await RelaySpeedTestClient.measure(
                    server: server, pairedHostIDs: [], credentials: credentials(), progress: { _ in }
                )
                #expect(result.latencyMilliseconds.count == 5)
                #expect(result.averageLatency > 0 && result.connectionMilliseconds > 0)
                #expect(result.uploadMbps.isFinite && result.uploadMbps > 0)
                #expect(result.downloadMbps.isFinite && result.downloadMbps > 0)
            }
        }

        @Test("Metered probes require credentials and account for both directions")
        func authorizationAndAllowance() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-speed-test-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let access = try await RelayAccessService.open(directory: directory)
            do {
                let key = try await access.createAccount(name: "speed-test", monthlyBytes: 1_000_000, rateLimitBitsPerSecond: 100_000_000)
                let config = RelaySpeedTestConfiguration(payloadBytes: 65_536, chunkBytes: 16_384)
                try await withServer(configuration: config, access: access) { app, server in
                    do {
                        _ = try await RelaySpeedTestClient.measure(server: server, pairedHostIDs: [], credentials: credentials(), progress: { _ in })
                        Issue.record("Missing credentials must fail before any upload")
                    } catch {
                        #expect(error.localizedDescription.contains("access key"))
                    }
                    let business = app.relayAccessLimits.ingressBudget
                    #expect(business.reserve(account: key.accountID, bytes: 8 << 20))
                    defer { business.release(account: key.accountID, bytes: 8 << 20) }
                    _ = try await RelaySpeedTestClient.measure(server: server, pairedHostIDs: [], credentials: credentials(key.key), progress: { _ in })
                    #expect(business.usage(account: key.accountID).bytes == 8 << 20)
                    #expect(try await access.status(token: key.key).usedBytes == Int64(config.payloadBytes * 2))
                    try await access.setAccount(account: "speed-test", enabled: false)
                    await #expect(throws: (any Error).self) {
                        _ = try await RelaySpeedTestClient.measure(server: server, pairedHostIDs: [], credentials: credentials(key.key), progress: { _ in })
                    }
                }
                try await access.shutdown()
            } catch {
                try await access.shutdown()
                throw error
            }
        }

        @Test("Revoking the credential after upload returns the configured guidance before download", arguments: [nil, " \n\t ", "Contact agent@gravtice.com."] as [String?])
        func credentialRevokedDuringTransfer(help: String?) async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-speed-test-revocation-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let access = try await RelayAccessService.open(directory: directory, authenticationHelpMessage: help)
            do {
                let config = RelaySpeedTestConfiguration(payloadBytes: 65_536, chunkBytes: 16_384)
                let key = try await access.createAccount(name: "revocation", monthlyBytes: 1_000_000, rateLimitBitsPerSecond: 100_000_000)
                try await withServer(configuration: config, access: access) { _, server in
                    do {
                        _ = try await RelaySpeedTestClient.measure(server: server, pairedHostIDs: [], credentials: credentials(key.key)) { progress in
                            if progress.phase == .download, progress.fraction == 0 {
                                do { _ = try await access.rotateKey(account: key.accountID) }
                                catch { Issue.record(error) }
                            }
                        }
                        Issue.record("Revoked credentials must stop the transfer")
                    } catch let error as RelaySpeedTestError {
                        let original = "Relay credential expired or was revoked. Authenticate or pair again."
                        let expected = help == "Contact agent@gravtice.com." ? original + "\n\nContact agent@gravtice.com." : original
                        #expect(error.message == expected)
                    }
                    #expect(try await access.accountStatus(account: key.accountID).usedBytes == Int64(config.payloadBytes))
                }
                try await access.shutdown()
            } catch {
                try await access.shutdown()
                throw error
            }
        }

        @Test("The exact payload allowance succeeds and an insufficient allowance still fails", arguments: [-1, 0, RelaySpeedTestConfiguration.maximumChunkBytes])
        func allowanceBoundary(extraBytes: Int) async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-speed-test-boundary-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let access = try await RelayAccessService.open(directory: directory, authenticationHelpMessage: "Contact agent@gravtice.com.")
            do {
                let config = RelaySpeedTestConfiguration()
                let required = Int64(config.payloadBytes * 2)
                let key = try await access.createAccount(
                    name: "boundary", monthlyBytes: required + Int64(extraBytes), rateLimitBitsPerSecond: 100_000_000
                )
                try await withServer(configuration: config, access: access) { _, server in
                    if extraBytes < 0 {
                        do {
                            _ = try await RelaySpeedTestClient.measure(server: server, pairedHostIDs: [], credentials: credentials(key.key), progress: { _ in })
                            Issue.record("An insufficient allowance must not complete the test")
                        } catch {
                            #expect(error.localizedDescription == "Relay traffic quota is insufficient. Add quota or wait for the monthly reset.")
                        }
                    } else {
                        let result = try await RelaySpeedTestClient.measure(server: server, pairedHostIDs: [], credentials: credentials(key.key), progress: { _ in })
                        #expect(result.uploadMbps > 0 && result.downloadMbps > 0)
                        #expect(result.latencyMilliseconds.count == RelaySpeedTestConfiguration.pingCount)
                    }
                    let quota = try await access.status(token: key.key)
                    if extraBytes < 0 {
                        #expect(quota.usedBytes == required - Int64(config.chunkBytes))
                        #expect(quota.remainingBytes == Int64(config.chunkBytes + extraBytes))
                    } else {
                        #expect(quota.usedBytes == required)
                        #expect(quota.remainingBytes == Int64(extraBytes))
                    }
                }
                try await access.shutdown()
            } catch {
                try await access.shutdown()
                throw error
            }
        }

        @Test("Old Relays provide an actionable error without opening a business connection")
        func unsupportedRelay() async throws {
            let app = try await Application.make(.testing)
            do {
                try await app.server.start(address: .hostname("127.0.0.1", port: 0))
                let port = try #require(app.http.server.shared.localAddress?.port)
                do {
                    _ = try await RelaySpeedTestClient.measure(server: "ws://127.0.0.1:\(port)", pairedHostIDs: [], credentials: credentials(), progress: { _ in })
                    Issue.record("An old Relay must be reported as unsupported")
                } catch {
                    #expect(error.localizedDescription.contains("Update the Relay"))
                }
                await app.server.shutdown()
                try await app.asyncShutdown()
            } catch {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
        }

        @Test("Cancellation interrupts an active probe rather than waiting for its timeout")
        func cancellation() async throws {
            try await withServer { _, server in
                let phases = AsyncStream<RelaySpeedTestProgress.Phase>.makeStream()
                let task = Task {
                    try await RelaySpeedTestClient.measure(server: server, pairedHostIDs: [], credentials: credentials()) {
                        phases.continuation.yield($0.phase)
                    }
                }
                var iterator = phases.stream.makeAsyncIterator()
                #expect(await iterator.next() == .connecting)
                task.cancel()
                await #expect(throws: (any Error).self) { try await task.value }
                phases.continuation.finish()
            }
        }

        @Test("A limited WebSocket upgrade has an actionable error")
        func rateLimitedUpgrade() async throws {
            try await withServer(configuration: .init(payloadBytes: 16_384, chunkBytes: 16_384)) { _, server in
                for _ in 0..<6 {
                    _ = try await RelaySpeedTestClient.measure(server: server, pairedHostIDs: [], credentials: credentials(), progress: { _ in })
                }
                do {
                    _ = try await RelaySpeedTestClient.measure(server: server, pairedHostIDs: [], credentials: credentials(), progress: { _ in })
                    Issue.record("The seventh connection must be limited")
                } catch {
                    #expect(error.localizedDescription.contains("minute"))
                }
            }
        }

        @Test("A redirect cannot forward the Relay credential to another route")
        func redirectsAreNotFollowed() async throws {
            try await withServer(setup: { app in
                app.get("redirect", "api", "speed-test") { req in
                    #expect(req.headers.bearerAuthorization?.token == "fixture")
                    return req.redirect(to: "/leak")
                }
                app.get("leak") { _ in
                    Issue.record("The redirect target must never be requested")
                    return "unexpected"
                }
            }) { _, server in
                do {
                    _ = try await RelaySpeedTestClient.measure(server: server + "/redirect", pairedHostIDs: [], credentials: credentials("fixture"), progress: { _ in })
                    Issue.record("The redirect must be rejected")
                } catch {
                    #expect(error.localizedDescription.contains("redirects"))
                }
            }
        }

        @Test("A proxy dropping the upgrade has a useful diagnostic")
        func missingUpgrade() async throws {
            try await withServer(setup: { app in
                app.get("no-upgrade", "api", "speed-test") { _ in
                    try Response(status: .ok, body: .init(data: JSONEncoder().encode(RelaySpeedTestConfiguration())))
                }
            }) { _, server in
                do {
                    _ = try await RelaySpeedTestClient.measure(server: server + "/no-upgrade", pairedHostIDs: [], credentials: credentials(), progress: { _ in })
                    Issue.record("A plain HTTP response must not be treated as a successful WebSocket test")
                } catch {
                    #expect(error.localizedDescription.contains("WebSocket settings"))
                }
            }
        }

        @Test("A stalled native socket is closed by the controlled deadline")
        func boundedWait() async throws {
            try await withServer(setup: { app in
                let config = RelaySpeedTestConfiguration()
                app.get("stalled", "api", "speed-test") { req -> Response in
                    if req.headers.first(name: .upgrade)?.lowercased() == "websocket" {
                        let response = Response(status: .switchingProtocols)
                        response.upgrader = RelayWebSocketUpgrader { socket in
                            socket.onText { _, _ in }
                            socket.send(RelaySpeedTestControl.ready.rawValue, promise: nil)
                        }
                        return response
                    }
                    return try Response(status: .ok, body: .init(data: JSONEncoder().encode(config)))
                }
            }) { _, server in
                let clock = TestClock()
                let phases = AsyncStream<RelaySpeedTestProgress.Phase>.makeStream()
                defer { phases.continuation.finish() }
                let task = Task {
                    defer { phases.continuation.finish() }
                    return try await RelaySpeedTestClient.measure(
                        server: server + "/stalled", pairedHostIDs: [], credentials: credentials(),
                        clock: AnyClock(clock)
                    ) { phases.continuation.yield($0.phase) }
                }
                var iterator = phases.stream.makeAsyncIterator()
                while let phase = await iterator.next(), phase != .latency { }
                // Observe the timer registration before advancing virtual time.
                await #expect(throws: Clocks.SuspensionError.self) { try await clock.checkSuspension() }
                await clock.advance(by: .seconds(90))
                do {
                    _ = try await task.value
                    Issue.record("A stalled test must time out")
                } catch let error as URLError {
                    #expect(error.code == .timedOut)
                }
            }
        }

        @Test("Speed test flushes trailing metered usage immediately upon completion and early disconnect (F7)")
        func speedTestDisconnectFlushesImmediately() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-speed-flush-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let access = try await RelayAccessService.open(directory: directory)
            let observer = try await RelayAccessService.open(directory: directory)
            do {
                let config = RelaySpeedTestConfiguration(payloadBytes: 65_536, chunkBytes: 16_384)
                let key = try await access.createAccount(
                    name: "speed-flush", monthlyBytes: 2_000_000, rateLimitBitsPerSecond: 100_000_000
                )
                try await withServer(configuration: config, access: access) { _, server in
                    _ = try await RelaySpeedTestClient.measure(
                        server: server, pairedHostIDs: [], credentials: credentials(key.key), progress: { _ in }
                    )
                    // Independent handle reads SQLite directly without triggering `access.status()` flush.
                    #expect(try await observer.status(token: key.key).usedBytes == Int64(config.payloadBytes * 2))

                    // Early client disconnect mid-download also flushes promptly (< 250 ms, well under 500 ms timer).
                    let cancelTask = Task {
                        try await RelaySpeedTestClient.measure(
                            server: server, pairedHostIDs: [], credentials: credentials(key.key)
                        ) { progress in
                            if progress.phase == .download, progress.fraction == 0 {
                                withUnsafeCurrentTask { $0?.cancel() }
                            }
                        }
                    }
                    _ = await cancelTask.result
                    let expectedMin = Int64(config.payloadBytes * 3)
                    let deadline = ContinuousClock.now + .milliseconds(250)
                    var observed: Int64 = 0
                    while ContinuousClock.now < deadline {
                        observed = try await observer.status(token: key.key).usedBytes
                        if observed >= expectedMin {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(20))
                    }
                    #expect(observed >= expectedMin)
                }
                try await observer.shutdown()
                try await access.shutdown()
            } catch {
                try? await observer.shutdown()
                try? await access.shutdown()
                throw error
            }
        }
    }
#endif

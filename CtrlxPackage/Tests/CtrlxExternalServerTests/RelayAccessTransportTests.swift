import CtrlxEncryption
import CtrlxNetworking
import Foundation
import Synchronization
import Testing
import VaporTesting
@testable import CtrlxExternalServerLib

extension EnvSerializedSuites {
    @Suite("Metered Relay transport", .serialized)
    struct RelayAccessTransportTests {
        @Test("Access guidance is optional, trimmed, and changes only authentication failure text", arguments: [nil, "", " \n\t ", " \nContact agent@gravtice.com.\n "] as [String?])
        func accessHelpFormatting(help: String?) async throws {
            try await withRelay(env: help.map { ["RELAY_ACCESS_HELP_MESSAGE": $0] } ?? [:]) { app, _ in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "formatting", monthlyBytes: 100)
                let quota = try await service.status(token: key.key)
                let failure = RelayAccessFailure(code: .authenticationRequired, message: "Original reason.", quota: quota, requiredBytes: 10)
                let expectedMessage = help?.contains("agent@") == true
                    ? "Original reason.\n\nContact agent@gravtice.com." : "Original reason."
                #expect(relayAccessFailure(failure, using: service) == RelayAccessFailure(
                    code: .authenticationRequired, message: expectedMessage, quota: quota, requiredBytes: 10
                ))
                for code: RelayAccessFailure.Code in [.accessDenied, .accountDisabled, .quotaExceeded, .unavailable, .rateLimited] {
                    let other = RelayAccessFailure(code: code, message: "Original reason.", quota: quota, requiredBytes: 10)
                    #expect(relayAccessFailure(other, using: service) == other)
                }
                #expect(relayAccessFailure(CancellationError(), using: service) == RelayAccessFailure(
                    code: .unavailable, message: "Relay quota storage is unavailable. Please try again later."
                ))
            }
        }

        @Test("Status and first pairing return configured guidance without changing codes, HTTP status, or valid pairing")
        func accessHelpHTTP() async throws {
            let help = "此公共 Relay 供交流学习使用。请发送邮件至 agent@gravtice.com 申请 Access Token。"
            try await withRelay(env: ["RELAY_ACCESS_HELP_MESSAGE": help]) { app, port in
                let service = try #require(app.relayAccess)
                let revoked = try await service.createAccount(name: "alice", monthlyBytes: 100)
                let valid = try await service.rotateKey(account: revoked.accountID)
                let registration = PairingRegistration(
                    deviceId: "host", deviceName: "Host", pairingCode: "HELP01",
                    publicKey: "host-key", publicKeyId: "host-id", username: "tester"
                )
                let body = try JSONEncoder().encode(registration)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                for token: String? in [nil, String(repeating: "x", count: 64), revoked.key] {
                    let response = try await request(port: port, path: "/api/access/status", method: "GET", token: token)
                    #expect(response.1 == 200)
                    #expect(response.2 == "no-store")
                    let status = try decoder.decode(RelayAccessStatus.self, from: response.0)
                    #expect(status.metered)
                    #expect(status.quota == nil)
                    #expect(status.failure?.code == .authenticationRequired)
                    #expect(status.failure?.message == "Relay credential expired or was revoked. Authenticate or pair again.\n\n" + help)

                    let pairing = try await request(port: port, path: "/api/pairing/register", method: "POST", token: token, body: body)
                    #expect(pairing.1 == 200)
                    guard case let .error(error) = try decoder.decode(PairingResponse.self, from: pairing.0) else {
                        Issue.record("Unauthenticated pairing was accepted")
                        continue
                    }
                    #expect(error.code == RelayAccessFailure.Code.authenticationRequired.rawValue)
                    let reason = token == nil ? "Enter a Relay access key or pair this device again."
                        : "Relay credential expired or was revoked. Authenticate or pair again."
                    #expect(error.message == reason + "\n\n" + help)
                }
                let status = try await request(port: port, path: "/api/access/status?role=account", method: "GET", token: valid.key)
                #expect(try decoder.decode(RelayAccessStatus.self, from: status.0).quota?.accountID == valid.accountID)
                let created = try await request(port: port, path: "/api/pairing/register", method: "POST", token: valid.key, body: body)
                guard case let .registered(info) = try decoder.decode(PairingResponse.self, from: created.0) else {
                    Issue.record("Authenticated pairing was rejected")
                    return
                }
                #expect(info.relayCredential != nil)
                let completion = PairingCompletion(
                    pairingCode: registration.pairingCode, deviceId: "viewer", deviceName: "Viewer", publicKey: "viewer-key", publicKeyId: "viewer-id"
                )
                let completed = try await request(port: port, path: "/api/pairing/complete", method: "POST", body: JSONEncoder().encode(completion))
                guard case let .paired(viewer) = try decoder.decode(PairingResponse.self, from: completed.0) else {
                    Issue.record("Viewer pairing completion was rejected")
                    return
                }
                #expect(viewer.pairId == info.pairId)
                #expect(viewer.partnerPublicKey == registration.publicKey)
                #expect(viewer.relayCredential != nil)
            }
        }

        @Test("WebSocket authentication guidance arrives before rejection and cannot replace a valid peer")
        func accessHelpWebSocket() async throws {
            let help = "Contact agent@gravtice.com."
            try await withRelay(env: ["RELAY_ACCESS_HELP_MESSAGE": help]) { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "alice", monthlyBytes: 100)
                let (pair, hostKey, viewerKey) = try await makePair(service: service, key: key.key, code: "HELP02")
                await app.pairingService.installPair(pair)
                _ = try await service.rotateKey(account: key.accountID)
                let good = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: viewerKey, frames: WireFrames())
                try #require(await wait { await app.connectionHub.isViewerConnected(pairId: pair.id) })
                let original = try #require(await app.connectionHub.getConnection(pairId: pair.id, deviceType: .viewer))
                for token: String? in [nil, String(repeating: "x", count: 64), key.key, hostKey] {
                    let frames = WireFrames()
                    let rejected = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: token, frames: frames)
                    try #require(await wait { rejected.isClosed })
                    let error = try #require(frames.errors().first)
                    let failure = try #require(error.relayAccess)
                    if token == hostKey {
                        #expect(failure.code == .accessDenied)
                        #expect(!failure.message.contains(help))
                    } else {
                        #expect(failure.code == .authenticationRequired)
                        #expect(failure.message.hasSuffix("\n\n" + help))
                    }
                    #expect(error.code == failure.code.rawValue)
                    #expect(error.message == failure.message)
                    #expect(error.recoverable == false)
                    let current = await app.connectionHub.getConnection(pairId: pair.id, deviceType: .viewer)
                    #expect(current?.webSocket === original.webSocket)
                    #expect(!good.isClosed)
                }
                try await good.close()
            }
        }

        @Test("Access guidance does not enable account authentication on an open Relay")
        func accessHelpOpenMode() async throws {
            try await withRelay(env: ["RELAY_ACCESS_MODE": "open", "RELAY_ACCESS_HELP_MESSAGE": "Contact agent@gravtice.com."]) { app, port in
                #expect(app.relayAccess == nil)
                let response = try await request(port: port, path: "/api/access/status", method: "GET")
                #expect(response.1 == 200)
                #expect(try JSONDecoder().decode(RelayAccessStatus.self, from: response.0) == RelayAccessStatus(metered: false))
                let registration = PairingRegistration(
                    deviceId: "host", deviceName: "Host", pairingCode: "HELP03",
                    publicKey: "dGVzdC1tYWMtcHVibGljLWtleS0wMTIzNDU2Nzg5MDEyMw==", publicKeyId: "host-id", username: "tester"
                )
                let created = try await request(port: port, path: "/api/pairing/register", method: "POST", body: JSONEncoder().encode(registration))
                #expect(created.1 == 200)
                guard case .registered = try JSONDecoder().decode(PairingResponse.self, from: created.0) else {
                    Issue.record("Open Relay pairing was rejected")
                    return
                }
            }
        }

        @Test("One account shapes text and binary traffic across pairings and both directions, preserving each stream's order", arguments: [false, true])
        func sharedAccountBandwidth(binary: Bool) async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "alice", monthlyBytes: 1_000_000, rateLimitBitsPerSecond: 800_000)
                let (pairA, hostAKey, viewerAKey) = try await makePair(service: service, key: key.key, code: "RATE01")
                let (pairB, hostBKey, viewerBKey) = try await makePair(service: service, key: key.key, code: "RATE02")
                await app.pairingService.installPair(pairA)
                await app.pairingService.installPair(pairB)
                let hostAFrames = WireFrames(), viewerAFrames = WireFrames(), viewerBFrames = WireFrames()
                let hostA = try await connect(port: port, pairID: pairA.id, role: "host", device: "host", token: hostAKey, frames: hostAFrames)
                let viewerA = try await connect(port: port, pairID: pairA.id, role: "viewer", device: "viewer", token: viewerAKey, frames: viewerAFrames)
                let hostB = try await connect(port: port, pairID: pairB.id, role: "host", device: "host", token: hostBKey, frames: WireFrames())
                let viewerB = try await connect(port: port, pairID: pairB.id, role: "viewer", device: "viewer", token: viewerBKey, frames: viewerBFrames)
                try #require(await wait {
                    let a = await app.connectionHub.isViewerConnected(pairId: pairA.id)
                    let b = await app.connectionHub.isViewerConnected(pairId: pairB.id)
                    return a && b
                })
                if binary {
                    try await registerBinary(hostA, viewerA, pairID: pairA.id)
                    try await registerBinary(hostB, viewerB, pairID: pairB.id)
                    try #require(await wait {
                        let a = await app.connectionHub.supportsTransport(pairId: pairA.id, deviceType: .viewer)
                        let b = await app.connectionHub.supportsTransport(pairId: pairB.id, deviceType: .viewer)
                        return a && b
                    })
                }
                let frames = try (0..<4).map { id in
                    binary ? try RelayTransportFrame(id: UUID(), offset: 0, total: 16_384, bytes: Data(repeating: UInt8(id), count: 16_384)).encode() : bandwidthFrame(id: id)
                }
                let start = ContinuousClock.now
                try await hostA.send(raw: frames[0], opcode: binary ? .binary : .text)
                try await hostA.send(raw: frames[1], opcode: binary ? .binary : .text)
                try await viewerA.send(raw: frames[2], opcode: binary ? .binary : .text)
                try await hostB.send(raw: frames[3], opcode: .binary)
                try #require(await wait {
                    binary ? (viewerAFrames.chunks.count == 2 && hostAFrames.chunks.count == 1 && viewerBFrames.chunks.count == 1)
                        : (viewerAFrames.encryptedCount == 2 && hostAFrames.encryptedCount == 1 && viewerBFrames.encryptedCount == 1)
                })
                let total = frames.reduce(0) { $0 + $1.count + (binary ? RelayTransportFrame.headerBytes : 0) }
                let minimum = Double(total) / 100_000
                #expect(start.duration(to: .now) >= .seconds(minimum * 0.95))
                if binary {
                    #expect(viewerAFrames.chunks == Array(frames.prefix(2)))
                } else {
                    #expect(viewerAFrames.encryptedMessages == frames.prefix(2).map { String(decoding: $0, as: UTF8.self) })
                }
                #expect(try await service.status(token: key.key).usedBytes == Int64(total))
                #expect(hostAFrames.failures().isEmpty && viewerAFrames.failures().isEmpty && viewerBFrames.failures().isEmpty)
                try await hostA.close()
                try await viewerA.close()
                try await hostB.close()
                try await viewerB.close()
            }
        }

        @Test("Heartbeats bypass a waiting transfer, live rate changes apply, and disconnect cancels without charging")
        func shapingLiveness() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "alice", monthlyBytes: 1_000_000, rateLimitBitsPerSecond: 8_000)
                let (pair, hostKey, viewerKey) = try await makePair(service: service, key: key.key, code: "RATE03")
                await app.pairingService.installPair(pair)
                let hostFrames = WireFrames(), viewerFrames = WireFrames()
                let host = try await connect(port: port, pairID: pair.id, role: "host", device: "host", token: hostKey, frames: hostFrames)
                let viewer = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: viewerKey, frames: viewerFrames)
                try #require(await wait { await app.connectionHub.isViewerConnected(pairId: pair.id) })
                let raw = bandwidthFrame(id: 1)
                try await host.send(raw: raw, opcode: .text)
                try await host.send(#"{"type":"ping"}"#)
                try #require(await wait { hostFrames.pongCount == 1 })
                #expect(viewerFrames.encryptedCount == 0)
                #expect(try await service.status(token: key.key).usedBytes == 0)
                try await service.setAccount(account: "alice", rateLimitBitsPerSecond: 8_000_000)
                try #require(await wait { viewerFrames.encryptedCount == 1 })
                #expect(try await service.status(token: key.key).usedBytes == Int64(raw.count))

                try await service.setAccount(account: "alice", rateLimitBitsPerSecond: 8_000)
                try await host.send(raw: raw, opcode: .text)
                try await Task.sleep(for: .milliseconds(100))
                try await host.close()
                try #require(await wait { await !app.connectionHub.isHostConnected(pairId: pair.id) })
                #expect(viewerFrames.encryptedCount == 1)
                #expect(try await service.status(token: key.key).usedBytes == Int64(raw.count))
                try await viewer.send(#"{"type":"ping"}"#)
                try #require(await wait { viewerFrames.pongCount == 1 })
                #expect(!viewer.isClosed)
                try await viewer.close()
            }
        }

        @Test("Negotiated binary chunks forward unchanged, ACK only after forwarding, and charge both egress directions")
        func binaryChunksAndQuota() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "binary", monthlyBytes: 1_000_000)
                let (pair, hostKey, viewerKey) = try await makePair(service: service, key: key.key, code: "BIN001")
                await app.pairingService.installPair(pair)
                let hostFrames = WireFrames(), viewerFrames = WireFrames()
                let host = try await connect(port: port, pairID: pair.id, role: "host", device: "host", token: hostKey, frames: hostFrames)
                let viewer = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: viewerKey, frames: viewerFrames)
                defer { host.close(promise: nil)
                    viewer.close(promise: nil)
                }
                try await registerBinary(host, viewer, pairID: pair.id)
                try #require(await wait { await app.connectionHub.supportsTransport(pairId: pair.id, deviceType: .viewer) })
                let body = try RelayTransportFrame.envelope(.init(ciphertext: Data(repeating: 42, count: 80_000), senderKeyId: "host-id"))
                let id = UUID()
                var sent: [Data] = []
                for offset in stride(from: 0, to: body.count, by: RelayTransportFrame.chunkBytes) {
                    let chunk = RelayTransportFrame(
                        id: id,
                        offset: offset,
                        total: body.count,
                        bytes: body.subdata(in: offset..<min(offset + RelayTransportFrame.chunkBytes, body.count))
                    )
                    let data = try chunk.encode()
                    sent.append(data)
                    try await host.send(raw: data, opcode: .binary)
                }
                try #require(await wait { hostFrames.binary.count == sent.count && viewerFrames.binary.count == sent.count })
                #expect(viewerFrames.binary == sent)
                #expect(try hostFrames.binary.map { try RelayTransportFrame(decoding: $0).isAcknowledgement }.allSatisfy { $0 })
                let charged = sent.reduce(0) { $0 + $1.count + RelayTransportFrame.headerBytes }
                #expect(try await service.status(token: key.key).usedBytes == Int64(charged))
                #expect(hostFrames.failures().isEmpty && viewerFrames.failures().isEmpty)
                let remaining = try await service.status(token: key.key).remainingBytes
                let principal = try await service.authenticate(hostKey)
                _ = try await service.admit(principal, bytes: Int(remaining - 1))
                let usage = try await service.status(token: key.key).usedBytes
                try await host.send(raw: sent[0], opcode: .binary)
                try #require(await wait { hostFrames.failures().contains { $0.code == .quotaExceeded } })
                #expect(viewerFrames.binary.count == sent.count)
                #expect(hostFrames.binary.count == sent.count)
                #expect(try await service.status(token: key.key).usedBytes == usage)
            }
        }

        @Test("Binary transport cannot deliver to a legacy recipient")
        func binaryRequiresBothRegistrations() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "legacy", monthlyBytes: 100_000)
                let (pair, hostKey, viewerKey) = try await makePair(service: service, key: key.key, code: "BIN002")
                await app.pairingService.installPair(pair)
                let hostFrames = WireFrames(), viewerFrames = WireFrames()
                let host = try await connect(port: port, pairID: pair.id, role: "host", device: "host", token: hostKey, frames: hostFrames)
                let viewer = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: viewerKey, frames: viewerFrames)
                defer { host.close(promise: nil)
                    viewer.close(promise: nil)
                }
                try await registerBinary(host, viewer, pairID: pair.id, viewerVersion: nil)
                try #require(await wait { await app.connectionHub.supportsTransport(pairId: pair.id, deviceType: .host) })
                let chunk = RelayTransportFrame(id: UUID(), offset: 0, total: 100, bytes: Data(count: 100))
                try await host.send(raw: chunk.encode(), opcode: .binary)
                try #require(await wait { host.isClosed })
                #expect(hostFrames.binary.isEmpty && viewerFrames.binary.isEmpty)
                #expect(try await service.status(token: key.key).usedBytes == 0)
                #expect(viewerFrames.failures().isEmpty)
            }
        }

        @Test("Registration advertises rate-adapted transport config and enforces peer chunk ceiling")
        func adaptiveTransportNegotiation() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let slowKey = try await service.createAccount(name: "slow", monthlyBytes: 10_000_000, rateLimitBitsPerSecond: 2_500_000)
                let fastKey = try await service.createAccount(name: "fast", monthlyBytes: 10_000_000, rateLimitBitsPerSecond: 100_000_000)
                let (slowPair, slowHostKey, slowViewerKey) = try await makePair(service: service, key: slowKey.key, code: "CFG001")
                let (fastPair, fastHostKey, fastViewerKey) = try await makePair(service: service, key: fastKey.key, code: "CFG002")
                await app.pairingService.installPair(slowPair)
                await app.pairingService.installPair(fastPair)

                let slowHostFrames = WireFrames(), slowViewerFrames = WireFrames()
                let slowHost = try await connect(port: port, pairID: slowPair.id, role: "host", device: "host", token: slowHostKey, frames: slowHostFrames)
                let slowViewer = try await connect(port: port, pairID: slowPair.id, role: "viewer", device: "viewer", token: slowViewerKey, frames: slowViewerFrames)
                defer {
                    slowHost.close(promise: nil)
                    slowViewer.close(promise: nil)
                }
                try await registerBinary(slowHost, slowViewer, pairID: slowPair.id)
                try #require(await wait { slowHostFrames.hostRegistered() != nil && slowViewerFrames.viewerRegistered() != nil })
                #expect(slowHostFrames.hostRegistered()?.relayTransportConfig == .legacyDefault)
                #expect(slowViewerFrames.viewerRegistered()?.relayTransportConfig == .legacyDefault)

                let fastHostFrames = WireFrames(), fastViewerFrames = WireFrames()
                let fastHost = try await connect(port: port, pairID: fastPair.id, role: "host", device: "host", token: fastHostKey, frames: fastHostFrames)
                let fastViewer = try await connect(port: port, pairID: fastPair.id, role: "viewer", device: "viewer", token: fastViewerKey, frames: fastViewerFrames)
                defer {
                    fastHost.close(promise: nil)
                    fastViewer.close(promise: nil)
                }
                try await registerBinary(fastHost, fastViewer, pairID: fastPair.id)
                try #require(await wait { fastHostFrames.hostRegistered() != nil && fastViewerFrames.viewerRegistered() != nil })
                let expectedFast = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 100_000_000)
                #expect(fastHostFrames.hostRegistered()?.relayTransportConfig == expectedFast)
                #expect(fastViewerFrames.viewerRegistered()?.relayTransportConfig == expectedFast)

                // Both peers advertise 64 KiB support -> Relay forwards 64 KiB chunks end-to-end and bills accurately.
                let body = try RelayTransportFrame.envelope(.init(ciphertext: Data(repeating: 9, count: 120_000), senderKeyId: "host-id"))
                let frame = RelayTransportFrame(id: UUID(), offset: 0, total: body.count, bytes: body.prefix(65_536))
                let wire = try frame.encode()
                try await fastHost.send(raw: wire, opcode: .binary)
                try #require(await wait { fastViewerFrames.binary.count == 1 && fastHostFrames.binary.count == 1 })
                #expect(fastViewerFrames.binary == [wire])
                #expect(try RelayTransportFrame(decoding: fastHostFrames.binary[0], maxChunkBytes: 65_536).isAcknowledgement)
                #expect(try await service.status(token: fastKey.key).usedBytes == Int64(wire.count + RelayTransportFrame.headerBytes))

                // If Viewer is legacy (omits maxRelayTransportChunkBytes), Relay rejects 64 KiB chunks from Host.
                let (mixedPair, mixedHostKey, mixedViewerKey) = try await makePair(service: service, key: fastKey.key, code: "CFG003")
                await app.pairingService.installPair(mixedPair)
                let mixedHostFrames = WireFrames(), mixedViewerFrames = WireFrames()
                let mixedHost = try await connect(port: port, pairID: mixedPair.id, role: "host", device: "host", token: mixedHostKey, frames: mixedHostFrames)
                let mixedViewer = try await connect(port: port, pairID: mixedPair.id, role: "viewer", device: "viewer", token: mixedViewerKey, frames: mixedViewerFrames)
                defer {
                    mixedHost.close(promise: nil)
                    mixedViewer.close(promise: nil)
                }
                try await registerBinary(mixedHost, mixedViewer, pairID: mixedPair.id, viewerMaxChunkBytes: nil)
                try #require(await wait { mixedViewerFrames.viewerRegistered() != nil && mixedHostFrames.hostRegistered() != nil })
                try await mixedHost.send(raw: wire, opcode: .binary)
                try #require(await wait { mixedHost.isClosed })
                #expect(mixedViewerFrames.binary.isEmpty)
            }
        }

        @Test("Live account rate changes push transport config updates only to adaptive peers without reconnect (F8)")
        func liveAccountRateChangesPushTransportConfig() async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-live-rate-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            try await withRelay(env: ["DATA_DIRECTORY": directory.path]) { app, port in
                let service = try #require(app.relayAccess)
                let admin = try await RelayAccessService.open(directory: directory)
                defer { Task { try? await admin.shutdown() } }

                let key = try await service.createAccount(name: "dynamic", monthlyBytes: 20_000_000, rateLimitBitsPerSecond: 2_500_000)
                let (adaptivePair, adaptiveHostKey, adaptiveViewerKey) = try await makePair(service: service, key: key.key, code: "DYN001")
                let (legacyPair, legacyHostKey, legacyViewerKey) = try await makePair(service: service, key: key.key, code: "DYN002")
                await app.pairingService.installPair(adaptivePair)
                await app.pairingService.installPair(legacyPair)

                let adaptiveHostFrames = WireFrames(), adaptiveViewerFrames = WireFrames()
                let legacyHostFrames = WireFrames(), legacyViewerFrames = WireFrames()
                let adaptiveHost = try await connect(port: port, pairID: adaptivePair.id, role: "host", device: "host", token: adaptiveHostKey, frames: adaptiveHostFrames)
                let adaptiveViewer = try await connect(port: port, pairID: adaptivePair.id, role: "viewer", device: "viewer", token: adaptiveViewerKey, frames: adaptiveViewerFrames)
                let legacyHost = try await connect(port: port, pairID: legacyPair.id, role: "host", device: "host", token: legacyHostKey, frames: legacyHostFrames)
                let legacyViewer = try await connect(port: port, pairID: legacyPair.id, role: "viewer", device: "viewer", token: legacyViewerKey, frames: legacyViewerFrames)
                defer {
                    adaptiveHost.close(promise: nil)
                    adaptiveViewer.close(promise: nil)
                    legacyHost.close(promise: nil)
                    legacyViewer.close(promise: nil)
                }

                try await registerBinary(adaptiveHost, adaptiveViewer, pairID: adaptivePair.id)
                try await registerBinary(legacyHost, legacyViewer, pairID: legacyPair.id, hostMaxChunkBytes: nil, viewerMaxChunkBytes: nil)
                try #require(await wait {
                    adaptiveHostFrames.hostRegistered() != nil
                        && adaptiveViewerFrames.viewerRegistered() != nil
                        && legacyHostFrames.hostRegistered() != nil
                        && legacyViewerFrames.viewerRegistered() != nil
                })
                #expect(adaptiveHostFrames.hostRegistered()?.relayTransportConfig == .legacyDefault)
                #expect(adaptiveViewerFrames.viewerRegistered()?.relayTransportConfig == .legacyDefault)

                // Same-tier rate change (2.5 -> 1.0 Mbps, both .legacyDefault) must not emit duplicate config pushes.
                try await service.setAccount(account: "dynamic", rateLimitBitsPerSecond: 1_000_000)
                try await Task.sleep(for: .milliseconds(50))
                #expect(adaptiveHostFrames.transportConfigUpdates().isEmpty)
                #expect(adaptiveViewerFrames.transportConfigUpdates().isEmpty)

                // Out-of-process upgrade to 100 Mbps pushes expanded config once TTL expires and a frame/ping arrives.
                try await admin.setAccount(account: "dynamic", rateLimitBitsPerSecond: 100_000_000)
                try await Task.sleep(for: .milliseconds(1_050))
                try await adaptiveViewer.send(#"{"type":"ping"}"#)
                let expectedFast = RelayTransportConfig.recommended(rateLimitBitsPerSecond: 100_000_000)
                try #require(await wait {
                    adaptiveHostFrames.transportConfigUpdates().last == expectedFast
                        && adaptiveViewerFrames.transportConfigUpdates().last == expectedFast
                })
                // Legacy peers never receive the new control message.
                #expect(legacyHostFrames.transportConfigUpdates().isEmpty)
                #expect(legacyViewerFrames.transportConfigUpdates().isEmpty)

                // Downgrade to 0.5 Mbps pushes .legacyDefault back to both adaptive peers immediately.
                try await service.setAccount(account: "dynamic", rateLimitBitsPerSecond: 500_000)
                try #require(await wait {
                    adaptiveHostFrames.transportConfigUpdates().count == 2
                        && adaptiveViewerFrames.transportConfigUpdates().count == 2
                })
                #expect(adaptiveHostFrames.transportConfigUpdates().last == .legacyDefault)
                #expect(adaptiveViewerFrames.transportConfigUpdates().last == .legacyDefault)
                #expect(legacyHostFrames.transportConfigUpdates().isEmpty)
                #expect(legacyViewerFrames.transportConfigUpdates().isEmpty)

                try await admin.shutdown()
            }
        }

        private func registerBinary(
            _ host: WebSocket,
            _ viewer: WebSocket,
            pairID: String,
            viewerVersion: Int? = RelayTransportFrame.version,
            hostMaxChunkBytes: Int? = RelayTransportConfig.maximumChunkBytes,
            viewerMaxChunkBytes: Int? = RelayTransportConfig.maximumChunkBytes
        ) async throws {
            try await host.send(raw: RelayPayloadLimits.encodeFrame(.registerHost(.init(
                pairId: pairID,
                deviceId: "host",
                deviceName: "Host",
                publicKey: "host-key",
                publicKeyId: "host-id",
                username: "tester",
                maxRelayTransportChunkBytes: hostMaxChunkBytes
            ))), opcode: .binary)
            try await viewer.send(raw: RelayPayloadLimits.encodeFrame(.registerViewer(.init(
                pairId: pairID,
                deviceId: "viewer",
                deviceName: "Viewer",
                publicKey: "viewer-key",
                publicKeyId: "viewer-id",
                relayTransportVersion: viewerVersion,
                maxRelayTransportChunkBytes: viewerMaxChunkBytes
            ))), opcode: .binary)
        }

        private func bandwidthFrame(id: Int) -> Data {
            Data("{\"type\":\"encrypted\",\"payload\":{\"payload\":{\"ciphertext\":\"\(String(repeating: "A", count: 20_000))\",\"senderKeyId\":\"\(id)\",\"version\":1}}}".utf8)
        }

        @Test("Credentials cannot cross roles, devices or pairings; a rejected socket cannot replace a valid one")
        func scopesAndReplacement() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "alice", monthlyBytes: 100_000)
                let (pair, host, viewer) = try await makePair(service: service, key: key.key, code: "ABC123")
                await app.pairingService.installPair(pair)
                let frames = WireFrames()
                let good = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: viewer, frames: frames)
                try #require(await wait { await app.connectionHub.isViewerConnected(pairId: pair.id) })
                let original = try #require(await app.connectionHub.getConnection(pairId: pair.id, deviceType: .viewer))
                let badFrames = WireFrames()
                let bad = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: host, frames: badFrames)
                #expect(await wait { bad.isClosed })
                let current = await app.connectionHub.getConnection(pairId: pair.id, deviceType: .viewer)
                #expect(current?.webSocket === original.webSocket)
                #expect(!good.isClosed)
                #expect(badFrames.failures().first?.code == .accessDenied)
                await #expect(throws: RelayAccessFailure.self) {
                    try await service.authenticate(viewer, pairID: "another", role: "viewer", deviceID: "viewer")
                }
                await #expect(throws: RelayAccessFailure.self) {
                    try await service.authenticate(viewer, pairID: pair.id, role: "viewer", deviceID: "another")
                }
                try await good.close()
            }
        }

        @Test("Bidirectional raw bytes are charged once; quota denial closes both peers, preserves pairing, and top-up permits reconnect")
        func transferAndTopUp() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let raw = Data(#"{"type":"encrypted","payload":{"payload":{"ciphertext":"AQIDBA==","senderKeyId":"test","version":1}}}"#.utf8)
                let key = try await service.createAccount(name: "alice", monthlyBytes: Int64(raw.count * 2 + 1))
                let (pair, hostKey, viewerKey) = try await makePair(service: service, key: key.key, code: "DEF456")
                await app.pairingService.installPair(pair)
                let hostFrames = WireFrames()
                let viewerFrames = WireFrames()
                let host = try await connect(port: port, pairID: pair.id, role: "host", device: "host", token: hostKey, frames: hostFrames)
                let viewer = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: viewerKey, frames: viewerFrames)
                try #require(await wait { await app.connectionHub.isViewerConnected(pairId: pair.id) })
                try await host.send(raw: raw, opcode: .text)
                try #require(await wait { viewerFrames.encryptedCount == 1 })
                try await viewer.send(raw: raw, opcode: .text)
                try #require(await wait { hostFrames.encryptedCount == 1 })
                #expect(try await service.status(token: key.key).usedBytes == Int64(raw.count * 2))
                try await host.send(raw: raw, opcode: .text)
                #expect(await wait { host.isClosed && viewer.isClosed })
                #expect(viewerFrames.failures().first?.code == .quotaExceeded)
                #expect(viewerFrames.failures().first?.quota?.remainingBytes == 1)
                #expect(viewerFrames.encryptedCount == 1)
                #expect(await app.pairingService.getPair(pairId: pair.id)?.id == pair.id)
                let status = try await service.status(token: viewerKey)
                _ = try await service.addQuota(account: key.accountID, month: status.period, bytes: 1_000, requestID: "support", reason: "test")
                let retry = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: viewerKey, frames: WireFrames())
                #expect(await wait { await app.connectionHub.isViewerConnected(pairId: pair.id) })
                try await retry.close()
            }
        }

        @Test("Review invitation HTTP endpoints require account authority and preserve normal E2EE pairing")
        func reviewInvitationHTTP() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "review", monthlyBytes: 100_000)
                let invitationToken = String(repeating: "AB", count: 32)
                let registration = PairingRegistration(
                    deviceId: "review-host", deviceName: "Review Host", pairingCode: invitationToken,
                    publicKey: "host-key", publicKeyId: "host-id", username: "review"
                )
                let body = try JSONEncoder().encode(registration)
                let denied = try await request(port: port, path: "/api/pairing/review-invitations", method: "POST", body: body)
                guard case .error = try JSONDecoder().decode(PairingResponse.self, from: denied.0) else {
                    Issue.record("Anonymous invitation was accepted")
                    return
                }
                let created = try await request(
                    port: port, path: "/api/pairing/review-invitations", method: "POST", token: key.key, body: body
                )
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                guard case let .registered(info) = try decoder.decode(PairingResponse.self, from: created.0) else {
                    Issue.record("Expected an authenticated invitation")
                    return
                }
                #expect(info.expiresAt != nil)
                let completion = PairingCompletion(
                    pairingCode: invitationToken, deviceId: "reviewer", deviceName: "Reviewer",
                    publicKey: "viewer-key", publicKeyId: "viewer-id"
                )
                let completed = try await request(
                    port: port, path: "/api/pairing/complete", method: "POST", body: JSONEncoder().encode(completion)
                )
                guard case let .paired(viewer) = try JSONDecoder().decode(PairingResponse.self, from: completed.0) else {
                    Issue.record("Expected ordinary pairing completion")
                    return
                }
                #expect(viewer.partnerPublicKey == registration.publicKey)
                #expect(viewer.pairId == info.pairId)
                let revoked = try await request(
                    port: port, path: "/api/pairing/review-invitations/\(info.pairId)", method: "DELETE", token: key.key
                )
                #expect(revoked.1 == 204)
                #expect(await app.pairingService.getPair(pairId: info.pairId) == nil)
                await #expect(throws: RelayAccessFailure.self) {
                    try await service.authenticate(viewer.relayCredential)
                }
            }
        }

        @Test("HTTP status works at zero quota while unauthorized pair deletion is rejected")
        func httpPermissions() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "alice", monthlyBytes: 0)
                let registration = PairingRegistration(
                    deviceId: "host",
                    deviceName: "Host",
                    pairingCode: "GHI789",
                    publicKey: "host-key",
                    publicKeyId: "host-id",
                    username: "tester"
                )
                let response = try await request(
                    port: port,
                    path: "/api/pairing/register",
                    method: "POST",
                    token: key.key,
                    body: JSONEncoder().encode(registration)
                )
                let result = try JSONDecoder().decode(PairingResponse.self, from: response.0)
                guard case let .registered(info) = result else { Issue.record("Expected registered pairing")
                    return
                }
                let token = try #require(info.relayCredential)
                let pendingResponse = try await request(port: port, path: "/api/pairing/\(info.pairId)/status", method: "GET", token: token)
                let pending = try JSONDecoder().decode(PairingStatus.self, from: pendingResponse.0)
                #expect(pending.valid)
                #expect(pending.pairingCompleted == false)
                let completion = PairingCompletion(pairingCode: "GHI789", deviceId: "viewer", deviceName: "Viewer", publicKey: "viewer-key", publicKeyId: "viewer-id")
                _ = try await request(port: port, path: "/api/pairing/complete", method: "POST", body: JSONEncoder().encode(completion))
                let completedResponse = try await request(port: port, path: "/api/pairing/\(info.pairId)/status", method: "GET", token: token)
                let completed = try JSONDecoder().decode(PairingStatus.self, from: completedResponse.0)
                #expect(completed.pairingCompleted == true)
                #expect(!completed.viewerConnected)
                let denied = try await request(port: port, path: "/api/pairing/\(info.pairId)", method: "DELETE")
                #expect(denied.1 == 401)
                let statusResponse = try await request(port: port, path: "/api/access/status", method: "GET", token: token)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let status = try decoder.decode(RelayAccessStatus.self, from: statusResponse.0)
                #expect(status.quota?.remainingBytes == 0)
                #expect(status.failure == nil)
                #expect(statusResponse.2 == "no-store")
                let wrongRole = try await request(port: port, path: "/api/access/status?role=account", method: "GET", token: token)
                #expect(try decoder.decode(RelayAccessStatus.self, from: wrongRole.0).failure?.code == .accessDenied)
                let accountStatus = try await request(port: port, path: "/api/access/status?role=account", method: "GET", token: key.key)
                #expect(try decoder.decode(RelayAccessStatus.self, from: accountStatus.0).quota?.accountID == key.accountID)
                let allowed = try await request(port: port, path: "/api/pairing/\(info.pairId)", method: "DELETE", token: token)
                #expect(allowed.1 == 204)
                await #expect(throws: RelayAccessFailure.self) { try await service.status(token: token) }
            }
        }

        @Test("Anonymous status flooding cannot throttle an authenticated account behind the same proxy")
        func statusLimitIsolation() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "valid", monthlyBytes: 100)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                for _ in 0..<240 {
                    _ = try await request(port: port, path: "/api/access/status", method: "GET")
                }
                let denied = try await request(port: port, path: "/api/access/status", method: "GET")
                #expect(try decoder.decode(RelayAccessStatus.self, from: denied.0).failure?.code == .rateLimited)
                let allowed = try await request(port: port, path: "/api/access/status", method: "GET", token: key.key)
                #expect(try decoder.decode(RelayAccessStatus.self, from: allowed.0).quota?.accountID == key.accountID)
            }
        }

        @Test("Closing a Viewer while its ledger work is queued does not reject the healthy Host")
        func cancelledLedgerWork() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "cancel", monthlyBytes: 100_000)
                let (pair, hostKey, viewerKey) = try await makePair(service: service, key: key.key, code: "CAN123")
                await app.pairingService.installPair(pair)
                let frames = WireFrames()
                let host = try await connect(port: port, pairID: pair.id, role: "host", device: "host", token: hostKey, frames: frames)
                let viewer = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: viewerKey, frames: WireFrames())
                try #require(await wait {
                    let hostConnected = await app.connectionHub.isHostConnected(pairId: pair.id)
                    let viewerConnected = await app.connectionHub.isViewerConnected(pairId: pair.id)
                    return hostConnected && viewerConnected
                })
                let gate = LedgerGate()
                defer { gate.release() }
                let held = Task { try await service.perform { _ in gate.block() } }
                for await _ in gate.entered.stream {
                    break
                }
                try await viewer.send(#"{"type":"ping"}"#)
                try await Task.sleep(for: .milliseconds(100))
                try await viewer.close()
                // The queued pool job must drain before its cancelled caller
                // can finish unregistering the socket.
                gate.release()
                try await held.value
                try #require(await wait { await !app.connectionHub.isViewerConnected(pairId: pair.id) })
                try await host.send(#"{"type":"ping"}"#)
                #expect(await wait { frames.pongCount > 0 || host.isClosed })
                #expect(!host.isClosed)
                #expect(frames.failures().isEmpty)
                #expect(await app.connectionHub.isHostConnected(pairId: pair.id))
                try await host.close()
            }
        }

        @Test("A late rejection from a replaced socket cannot close its replacement or peer")
        func staleAccessRejection() async throws {
            try await withRelay { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "stale", monthlyBytes: 100_000)
                let (pair, hostKey, viewerKey) = try await makePair(service: service, key: key.key, code: "STA123")
                await app.pairingService.installPair(pair)
                let host = try await connect(port: port, pairID: pair.id, role: "host", device: "host", token: hostKey, frames: WireFrames())
                let old = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: viewerKey, frames: WireFrames())
                try #require(await wait { await app.connectionHub.isViewerConnected(pairId: pair.id) })
                let source = try #require(await app.connectionHub.getConnection(pairId: pair.id, deviceType: .viewer))
                let replacement = try await connect(port: port, pairID: pair.id, role: "viewer", device: "viewer", token: viewerKey, frames: WireFrames())
                try #require(await wait { old.isClosed })
                await app.connectionHub.rejectAccess(.init(code: .unavailable, message: "late failure"), pairID: pair.id, accountID: key.accountID, sourceWebSocket: source.webSocket)
                #expect(!host.isClosed && !replacement.isClosed)
                #expect(await app.connectionHub.isHostConnected(pairId: pair.id))
                #expect(await app.connectionHub.isViewerConnected(pairId: pair.id))
                try await replacement.close()
                try await host.close()
            }
        }

        @Test("Queued badge and alert push bodies consume the shared allowance and are not sent after denial")
        func pushAdmission() async throws {
            let log = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-quota-push-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: log) }
            try await withRelay(env: ["APNS_E2E_LOG_PATH": log.path]) { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "push", monthlyBytes: 100_000)
                var (pair, hostKey, _) = try await makePair(service: service, key: key.key, code: "PUS123")
                pair.pushToken = "disposable-push-token"
                await app.pairingService.installPair(pair)
                let frames = WireFrames()
                let host = try await connect(port: port, pairID: pair.id, role: "host", device: "host", token: hostKey, frames: frames)
                try #require(await wait { await app.connectionHub.isHostConnected(pairId: pair.id) })
                try await app.injectE2EPush(pairId: pair.id, hostBadge: 1, silent: true)
                try #require(await wait { (try? String(contentsOf: log, encoding: .utf8).split(separator: "\n").count) == 1 })
                let badge = try await service.status(token: key.key)
                #expect(badge.usedBytes > 0)
                try await app.injectE2EPush(pairId: pair.id, hostBadge: 2, silent: false)
                try #require(await wait { (try? String(contentsOf: log, encoding: .utf8).split(separator: "\n").count) == 2 })
                let alert = try await service.status(token: key.key)
                #expect(alert.usedBytes > badge.usedBytes)
                let principal = try await service.authenticate(hostKey)
                _ = try await service.admit(principal, bytes: Int(alert.remainingBytes - 1))
                try await app.injectE2EPush(pairId: pair.id, hostBadge: 3, silent: true)
                #expect(try await service.status(token: key.key).remainingBytes == 1)
                #expect(await wait { host.isClosed })
                #expect(frames.failures().first?.code == .quotaExceeded)
                let records = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
                    try JSONDecoder().decode(APNsPushLogEntry.self, from: Data($0.utf8))
                }
                #expect(records.count == 2)
                #expect(records.map(\.pushType) == ["alert", "alert"])
            }
        }

        @Test("Small APNs pushes pass a 16-second bulk backlog without losing device order or bypassing the account budget")
        func pushBandwidthWait() async throws {
            let log = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-shaped-push-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: log) }
            try await withRelay(env: ["APNS_E2E_LOG_PATH": log.path]) { app, port in
                let service = try #require(app.relayAccess)
                let keyA = try await service.createAccount(name: "busy", monthlyBytes: 20_000_000)
                let keyB = try await service.createAccount(name: "other", monthlyBytes: 20_000_000)
                var (pairA, hostAKey, _) = try await makePair(service: service, key: keyA.key, code: "APS001")
                var (sibling, siblingKey, _) = try await makePair(service: service, key: keyA.key, code: "APS002")
                var (pairB, hostBKey, _) = try await makePair(service: service, key: keyB.key, code: "APS003")
                pairA.pushToken = "device-a"
                sibling.pushToken = "device-a"
                pairB.pushToken = "device-b"
                await app.pairingService.installPair(pairA)
                await app.pairingService.installPair(sibling)
                await app.pairingService.installPair(pairB)
                let hostA = try await connect(port: port, pairID: pairA.id, role: "host", device: "host", token: hostAKey, frames: WireFrames())
                let hostSibling = try await connect(port: port, pairID: sibling.id, role: "host", device: "host", token: siblingKey, frames: WireFrames())
                let hostB = try await connect(port: port, pairID: pairB.id, role: "host", device: "host", token: hostBKey, frames: WireFrames())
                defer {
                    hostA.close(promise: nil)
                    hostSibling.close(promise: nil)
                    hostB.close(promise: nil)
                }
                let pairAID = pairA.id, siblingID = sibling.id, pairBID = pairB.id
                try #require(await wait {
                    let a = await app.connectionHub.isHostConnected(pairId: pairAID)
                    let sibling = await app.connectionHub.isHostConnected(pairId: siblingID)
                    let b = await app.connectionHub.isHostConnected(pairId: pairBID)
                    return a && sibling && b
                })
                func records() -> [APNsPushLogEntry] {
                    guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
                    return text.split(separator: "\n").compactMap {
                        try? JSONDecoder().decode(APNsPushLogEntry.self, from: Data($0.utf8))
                    }
                }
                let caller = try await service.authenticate(keyA.key)
                let started = ContinuousClock.now
                try await withThrowingTaskGroup(of: Void.self) { group in
                    // Five concurrent 1 MiB transfers occupy the default account
                    // budget for at least 16.7 seconds, matching the reported case.
                    for _ in 0..<5 {
                        group.addTask { try await service.pace(caller, bytes: 1 << 20) }
                    }
                    defer { group.cancelAll() }
                    try await Task.sleep(for: .milliseconds(100))
                    try await app.injectE2EPush(pairId: pairAID, hostBadge: 1, silent: false)
                    try await app.injectE2EPush(pairId: siblingID, hostBadge: 2, silent: true)
                    try await app.injectE2EPush(pairId: pairAID, hostBadge: 0, silent: true)
                    let otherStarted = ContinuousClock.now
                    try await app.injectE2EPush(pairId: pairBID, hostBadge: 7, silent: true)
                    try #require(await wait { records().contains { $0.pairId == pairBID } })
                    #expect(otherStarted.duration(to: .now) < .seconds(3))
                    try #require(await wait(timeout: .seconds(25)) { records().filter { $0.deviceToken == "device-a" }.count == 3 })
                    #expect(started.duration(to: .now) < .seconds(3))
                    let deviceA = records().filter { $0.deviceToken == "device-a" }
                    #expect(deviceA.map(\.aggregatedBadge) == [1, 3, 2])
                    #expect(deviceA.map(\.pairId) == [pairAID, siblingID, pairAID])
                    #expect(try await service.status(token: keyA.key).usedBytes > 0)
                    #expect(try await service.status(token: keyB.key).usedBytes > 0)
                    try await group.waitForAll()
                    #expect(started.duration(to: .now) >= .seconds(16))
                }
            }
        }

        @Test("A token changed during bandwidth admission cannot redirect a queued push or consume its quota")
        func pushTokenChangeDuringWait() async throws {
            let log = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-rerouted-push-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: log) }
            try await withRelay(env: ["APNS_E2E_LOG_PATH": log.path]) { app, port in
                let service = try #require(app.relayAccess)
                let key = try await service.createAccount(name: "push", monthlyBytes: 100_000, rateLimitBitsPerSecond: 1)
                var (pair, hostKey, _) = try await makePair(service: service, key: key.key, code: "TOK001")
                pair.pushToken = "old-device"
                await app.pairingService.installPair(pair)
                let host = try await connect(port: port, pairID: pair.id, role: "host", device: "host", token: hostKey, frames: WireFrames())
                defer { host.close(promise: nil) }
                let pairID = pair.id
                try #require(await wait { await app.connectionHub.isHostConnected(pairId: pairID) })
                try await app.injectE2EPush(pairId: pairID, hostBadge: 1, silent: true)
                try await Task.sleep(for: .milliseconds(100))
                pair.pushToken = "new-device"
                await app.pairingService.installPair(pair)
                try await service.setAccount(account: key.accountID, rateLimitBitsPerSecond: 8_000_000)
                try await app.injectE2EPush(pairId: pairID, hostBadge: 2, silent: true)
                try #require(await wait { (try? String(contentsOf: log, encoding: .utf8).split(separator: "\n").count) == 1 })
                let records = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
                    try JSONDecoder().decode(APNsPushLogEntry.self, from: Data($0.utf8))
                }
                #expect(records.map(\.deviceToken) == ["new-device"])
                #expect(records.map(\.hostBadge) == [2])
                let placeholder = EncryptedPayload(ciphertext: Data(), senderKeyId: "e2e-synthetic")
                let encoded = try JSONEncoder().encode(placeholder).base64EncodedString()
                let notification = EncryptedBadgeNotification(badge: 2, payload: EncryptedCtrlxPayload(encrypted: encoded, pairId: pairID))
                #expect(try await service.status(token: key.key).usedBytes == Int64(JSONEncoder().encode(notification).count))
                #expect(!host.isClosed)
            }
        }

        private func withRelay(env: [String: String] = [:], _ body: (Application, Int) async throws -> Void) async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-metered-transport-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let app = try await Application.make(.testing)
            do {
                try await configure(app, env: ["RELAY_ACCESS_MODE": "metered", "DATA_DIRECTORY": directory.path].merging(env) { _, value in value })
                app.http.server.configuration.hostname = "127.0.0.1"
                app.http.server.configuration.port = 0
                try await app.server.start()
                let port = try #require(app.http.server.shared.localAddress?.port)
                try await body(app, port)
                await app.server.shutdown()
                try await app.asyncShutdown()
            } catch {
                await app.server.shutdown()
                try await app.asyncShutdown()
                throw error
            }
        }

        private func makePair(service: RelayAccessService, key: String, code: String) async throws -> (Pair, String, String) {
            let host = try await service.register(PairingRegistration(
                deviceId: "host",
                deviceName: "Host",
                pairingCode: code,
                publicKey: "host-key",
                publicKeyId: "host-id",
                username: "tester"
            ), token: key)
            let (pair, viewer) = try await service.complete(PairingCompletion(
                pairingCode: code,
                deviceId: "viewer",
                deviceName: "Viewer",
                publicKey: "viewer-key",
                publicKeyId: "viewer-id"
            ))
            return try (pair, #require(host.relayCredential), #require(viewer.relayCredential))
        }

        private func connect(port: Int, pairID: String, role: String, device: String, token: String?, frames: WireFrames) async throws -> WebSocket {
            let (stream, continuation) = AsyncThrowingStream<WebSocket, any Error>.makeStream()
            WebSocket.connect(
                to: "ws://127.0.0.1:\(port)/api/ws?pairId=\(pairID)&deviceType=\(role)&deviceId=\(device)",
                headers: token.map { ["Authorization": "Bearer \($0)"] } ?? [:],
                configuration: .init(maxFrameSize: RelayPayloadLimits.maxWebSocketFrameBytes),
                on: MultiThreadedEventLoopGroup.singleton
            ) { socket in
                socket.onText { _, text in frames.append(text) }
                socket.onBinary { _, buffer in frames.appendBinary(Data(buffer.readableBytesView)) }
                continuation.yield(socket)
                continuation.finish()
            }.whenFailure { continuation.finish(throwing: $0) }
            var iterator = stream.makeAsyncIterator()
            return try #require(try await iterator.next())
        }

        private func request(port: Int, path: String, method: String, token: String? = nil, body: Data? = nil) async throws -> (Data, Int, String?) {
            let url = try #require(URL(string: "http://127.0.0.1:\(port)\(path)"))
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
            }
            if let token {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            return (data, http.statusCode, http.value(forHTTPHeaderField: "Cache-Control"))
        }

        private func wait(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if await condition() {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return await condition()
        }
    }
}

final private class WireFrames: Sendable {
    var chunks: [Data] {
        binary.filter { (try? RelayTransportFrame(decoding: $0).isAcknowledgement) == false }
    }

    private let storage = Mutex<[String]>([])
    private let binaryStorage = Mutex<[Data]>([])
    var binary: [Data] {
        binaryStorage.withLock { $0 }
    }

    func appendBinary(_ data: Data) {
        if RelayTransportFrame.recognizes(data) {
            binaryStorage.withLock { $0.append(data) }
        } else {
            append(String(decoding: data, as: UTF8.self))
        }
    }

    func append(_ text: String) {
        storage.withLock { $0.append(text) }
    }

    var encryptedCount: Int {
        storage.withLock { $0.filter { $0.contains("\"type\":\"encrypted\"") }.count }
    }

    var encryptedMessages: [String] {
        storage.withLock { $0.filter { $0.contains("\"type\":\"encrypted\"") } }
    }

    var pongCount: Int {
        storage.withLock { $0.filter { $0.contains("\"type\":\"pong\"") }.count }
    }

    func hostRegistered() -> HostRegisteredMessage? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return storage.withLock { texts in
            texts.compactMap {
                guard
                    let message = try? decoder.decode(WebSocketMessage.self, from: Data($0.utf8)),
                    case let .hostRegistered(response) = message else { return nil }
                return response
            }.first
        }
    }

    func viewerRegistered() -> ViewerRegisteredMessage? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return storage.withLock { texts in
            texts.compactMap {
                guard
                    let message = try? decoder.decode(WebSocketMessage.self, from: Data($0.utf8)),
                    case let .viewerRegistered(response) = message else { return nil }
                return response
            }.first
        }
    }

    func transportConfigUpdates() -> [RelayTransportConfig] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return storage.withLock { texts in
            texts.compactMap {
                guard
                    let message = try? decoder.decode(WebSocketMessage.self, from: Data($0.utf8)),
                    case let .relayTransportConfig(config) = message else { return nil }
                return config
            }
        }
    }

    func failures() -> [RelayAccessFailure] {
        errors().compactMap(\.relayAccess)
    }

    func errors() -> [ErrorMessage] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return storage.withLock { texts in
            texts.compactMap {
                guard
                    let message = try? decoder.decode(WebSocketMessage.self, from: Data($0.utf8)),
                    case let .error(error) = message else { return nil }
                return error
            }
        }
    }
}

/// Blocks only the dedicated ledger pool thread, leaving the network responsive.
final private class LedgerGate: @unchecked Sendable {
    let entered = AsyncStream<Void>.makeStream()
    private let condition = NSCondition()
    private var released = false

    func block() {
        condition.lock()
        defer { condition.unlock() }
        entered.continuation.yield()
        entered.continuation.finish()
        while !released {
            condition.wait()
        }
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

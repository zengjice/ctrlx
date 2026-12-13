#if os(macOS)
    import ConcurrencyExtras
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import DependenciesTestSupport
    import Foundation
    import NIOCore
    import Testing
    import Vapor
    @testable import CtrlxCommon
    @testable import CtrlxExternalServerLib
    @testable import CtrlxServerFeature

    extension EnvSerializedSuites {
        @Suite(.serialized, .dependency(SecretsService.inMemory()), .dependency(RelayCredentials.inMemory()), .dependency(PreferencesService.inMemory()), .dependency(DeviceNameClient(current: { "Test Host" })))
        @MainActor
        struct RelayHandshakeRecoveryTests {
            private func withRelay(_ operation: (HandshakeRelay) async throws -> Void) async throws {
                let version = VersionCompatibility.appVersionOverride
                VersionCompatibility.appVersionOverride = "3.1.33"
                defer { VersionCompatibility.appVersionOverride = version }
                let relay = try await HandshakeRelay.start()
                do {
                    try await operation(relay)
                    await relay.stop()
                } catch {
                    await relay.stop()
                    throw error
                }
            }

            private func wait(_ predicate: () -> Bool) async throws {
                let limit = ContinuousClock.now + .seconds(5)
                while !predicate(), ContinuousClock.now < limit {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(predicate())
            }

            @Test(arguments: [false, true])
            func lostHellosRecoverWithoutReplacingSockets(legacy: Bool) async throws {
                try await withRelay { relay in
                    relay.legacy = legacy
                    relay.failures["pair"] = .hello
                    let pair = try await relay.connectPair("pair")
                    try await wait {
                        relay.discarded > 0 && ((relay.registrations["pair"]?[.host] ?? 0) > 1 || (relay.registrations["pair"]?[.viewer] ?? 0) > 1)
                    }
                    #expect(!pair.host.isViewerConnected && !pair.viewer.isHostConnected)
                    relay.failures.removeValue(forKey: "pair")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    #expect(relay.opens["pair"]?[.host] == 1 && relay.opens["pair"]?[.viewer] == 1)
                    #expect((relay.registrations["pair"]?[.host] ?? 0) > 1 || (relay.registrations["pair"]?[.viewer] ?? 0) > 1)
                }
            }

            @Test(arguments: ["hello", "registration", "acknowledgement"])
            func persistentHandshakeFailureRebuildsOnlyItsPair(failure: String) async throws {
                try await withRelay { relay in
                    let stable = try await relay.connectPair("stable")
                    try await wait { stable.host.isViewerConnected && stable.viewer.isHostConnected }
                    relay.failures["broken"] = failure == "hello" ? .hello : failure == "registration" ? .registration : .acknowledgement
                    let broken = try await relay.connectPair("broken")
                    try await wait { (relay.opens["broken"]?[.host] ?? 0) > 1 || (relay.opens["broken"]?[.viewer] ?? 0) > 1 }
                    relay.failures.removeValue(forKey: "broken")
                    try await wait { broken.host.state.isConnected && broken.host.isViewerConnected && broken.viewer.isHostConnected }
                    #expect(stable.host.isViewerConnected && stable.viewer.isHostConnected)
                    #expect(relay.opens["stable"]?[.host] == 1 && relay.opens["stable"]?[.viewer] == 1)
                }
            }

            @Test(arguments: [false, true])
            func hostHelloDoesNotFinishUnacknowledgedViewerRegistration(hostDeparts: Bool) async throws {
                try await withRelay { relay in
                    relay.failures["token"] = .viewerAcknowledgement
                    let pair = try await relay.connectPair("token")
                    try await wait { pair.host.state.isConnected && pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    await pair.viewer.sendPushToken("pending-token")
                    #expect(relay.pushTokens["token", default: []].isEmpty)
                    if hostDeparts {
                        try await relay.send(.hostDisconnected, pair: "token", to: .viewer)
                        try await wait { !pair.viewer.isHostConnected }
                    }
                    try await wait { (relay.opens["token"]?[.viewer] ?? 0) > 1 }
                    relay.failures.removeValue(forKey: "token")
                    try await wait { relay.pushTokens["token", default: []].contains("pending-token") }
                    #expect(relay.opens["token"]?[.host] == 1)
                }
            }

            @Test
            func registrationAcknowledgementAfterHostHelloCompletesRecovery() async throws {
                try await withRelay { relay in
                    relay.failures["late-ack"] = .viewerAcknowledgement
                    let pair = try await relay.connectPair("late-ack")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    await pair.viewer.sendPushToken("pending-token")
                    relay.failures.removeValue(forKey: "late-ack")
                    await pair.viewer.reconnectImmediately()
                    try await wait { relay.pushTokens["late-ack", default: []].contains("pending-token") }
                    try await Task.sleep(for: .milliseconds(700))
                    #expect(pair.viewer.isHostConnected)
                    #expect(relay.opens["late-ack"]?[.viewer] == 1)
                }
            }

            @Test(arguments: [false, true])
            func failedManualViewerReconnectClearsPreviousHostReadiness(rejected: Bool) async throws {
                try await withRelay { relay in
                    let manager = try await ViewerConnectionManager()
                    relay.managers.append(manager)
                    let hosts = try await relay.connectManagedHosts(manager)
                    try await wait { manager.allHostsConnected }
                    let connection = try #require(manager.connection(for: hosts[0].id))
                    relay.failures[hosts[0].id] = rejected ? .viewerRegistrationRejected : .registration
                    await manager.reconnect(to: hosts[0], serverURL: relay.url, deviceId: "viewer", deviceName: "Viewer")
                    try await wait { relay.opens[hosts[0].id]?[.viewer] == 2 }
                    if rejected {
                        try await wait { connection.state == .disconnected }
                    }
                    #expect(!connection.isHostConnected)
                    #expect(connection.relayClient.connectedHostName == nil)
                    #expect(!manager.allHostsConnected)
                    #expect(manager.connection(for: hosts[1].id)?.isHostConnected == true)
                    #expect(relay.opens[hosts[1].id]?[.viewer] == 1)
                    relay.failures.removeValue(forKey: hosts[0].id)
                    if rejected {
                        await manager.reconnect(to: hosts[0], serverURL: relay.url, deviceId: "viewer", deviceName: "Viewer")
                    } else {
                        let registrations = relay.registrations[hosts[0].id]?[.viewer] ?? 0
                        await manager.refresh(pairedHosts: hosts, serverURL: relay.url, deviceId: "viewer", deviceName: "Viewer")
                        try await wait { (relay.registrations[hosts[0].id]?[.viewer] ?? 0) > registrations }
                    }
                    try await wait { manager.allHostsConnected }
                }
            }

            @Test
            func lostPresenceNotificationsCanRecoverFromAuthenticatedHellos() async throws {
                try await withRelay { relay in
                    relay.failures["presence"] = .presence
                    let pair = try await relay.connectPair("presence")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    #expect(relay.opens["presence"]?[.host] == 1 && relay.opens["presence"]?[.viewer] == 1)
                }
            }

            @Test
            func disconnectedPeerDoesNotCauseSocketChurn() async throws {
                try await withRelay { relay in
                    let pair = try await relay.connectPair("offline")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    await pair.viewer.disconnect()
                    try await wait { !pair.host.isViewerConnected }
                    await pair.host.reconnectImmediately()
                    try await Task.sleep(for: .milliseconds(700))
                    #expect(pair.host.state.isConnected && !pair.host.isViewerConnected)
                    #expect(relay.opens["offline"]?[.host] == 1)
                    // A later presence notification starts a fresh handshake.
                    await pair.viewer.enableReconnectAndRetry()
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                }
            }

            @Test
            func aLaterManualDisconnectRevokesThePendingReconnect() async throws {
                try await withRelay { relay in
                    let pair = try await relay.connectPair("cancel")
                    try await wait { pair.host.isViewerConnected && pair.viewer.isHostConnected }
                    let (gate, continuation) = AsyncStream<Void>.makeStream()
                    defer { continuation.finish() }
                    let entered = LockIsolated(false)
                    pair.host.onViewerUnavailable = {
                        entered.setValue(true)
                        for await _ in gate { }
                    }
                    let reconnect = Task { await pair.host.reconnect() }
                    try await wait { entered.value }
                    let disconnect = Task { await pair.host.disconnect() }
                    try await Task.sleep(for: .milliseconds(20))
                    continuation.finish()
                    await reconnect.value
                    await disconnect.value
                    #expect(pair.host.state == .disconnected)
                    #expect(relay.opens["cancel"]?[.host] == 1)
                }
            }

            @Test(arguments: [false, true])
            func versionMismatchCancelsHandshakeRecovery(host: Bool) async throws {
                try await withRelay { relay in
                    relay.failures["version"] = .hello
                    let pair = try await relay.connectPair("version")
                    try await wait { relay.discarded > 0 }
                    try await relay.send(.peerHello(.init(appVersion: "1.0", minRequiredPartnerVersion: "1.0")), pair: "version", to: host ? .host : .viewer)
                    try await wait { host ? pair.host.versionMismatch != nil : pair.viewer.versionMismatch != nil }
                    try await Task.sleep(for: .milliseconds(700))
                    #expect(relay.opens["version"]?[host ? .host : .viewer] == 1)
                }
            }

            @Test
            func manualViewerReconnectPreservesOtherHost() async throws {
                try await withRelay { relay in
                    let manager = try await ViewerConnectionManager()
                    relay.managers.append(manager)
                    let hosts = try await relay.connectManagedHosts(manager)
                    try await wait { manager.allHostsConnected }
                    await manager.reconnect(to: hosts[0], serverURL: relay.url, deviceId: "viewer", deviceName: "Viewer")
                    try await wait { manager.allHostsConnected && relay.opens[hosts[0].id]?[.viewer] == 2 }
                    #expect(relay.opens[hosts[1].id]?[.viewer] == 1 && relay.opens[hosts[1].id]?[.host] == 1)
                }
            }

            @Test(arguments: [false, true])
            func refreshRecoversOfflineOrMissingHostWithoutReplacingOnlineHost(missing: Bool) async throws {
                try await withRelay { relay in
                    let manager = try await ViewerConnectionManager()
                    relay.managers.append(manager)
                    let hosts = try await relay.connectManagedHosts(manager)
                    try await wait { manager.allHostsConnected }
                    let registrations = relay.registrations[hosts[1].id]?[.viewer] ?? 0
                    let requests = relay.stateRequests[hosts[0].id] ?? 0
                    if missing {
                        await manager.disconnect(from: hosts[1].id)
                    } else {
                        try await relay.send(.hostDisconnected, pair: hosts[1].id, to: .viewer)
                        try await wait { manager.connection(for: hosts[1].id)?.isHostConnected == false }
                    }
                    await manager.refresh(pairedHosts: hosts, serverURL: relay.url, deviceId: "viewer", deviceName: "Viewer")
                    try await wait { manager.allHostsConnected }
                    #expect(relay.opens[hosts[0].id]?[.viewer] == 1)
                    #expect((relay.registrations[hosts[1].id]?[.viewer] ?? 0) > registrations)
                    #expect(relay.opens[hosts[1].id]?[.viewer] == (missing ? 2 : 1))
                    try await wait { (relay.stateRequests[hosts[0].id] ?? 0) > requests }
                }
            }

            @Test
            func manualHostReconnectPreservesOtherViewer() async throws {
                try await withRelay { relay in
                    let key = StoredKeyPair.generateNew()
                    let settings = AppSettings()
                    settings.externalServerURL = relay.url.absoluteString
                    let manager = ConnectedViewerManager(settings: settings, e2eeService: E2EEService(keyPair: key), keyPair: key)
                    relay.hostManagers.append(manager)
                    for id in ["first", "second"] {
                        let crypto = E2EEService(keyPair: .generateNew())
                        let viewer = ViewerRelayClient(handshakeRetryInterval: .seconds(1))
                        relay.viewers.append(viewer)
                        settings.addPairing(.init(id: id, deviceName: id, partnerPublicKey: crypto.publicKey.base64EncodedString(), partnerPublicKeyId: crypto.keyId))
                        await viewer.connect(
                            serverURL: relay.url, pairId: id, deviceId: "viewer", deviceName: id,
                            publicKey: crypto.publicKey.base64EncodedString(), publicKeyId: crypto.keyId, e2eeService: crypto,
                            partnerPublicKey: key.publicKeyData.base64EncodedString(), partnerPublicKeyId: key.keyId
                        )
                    }
                    await manager.connectAll()
                    try await wait { manager.allViewersConnected && relay.viewers.allSatisfy(\.isHostConnected) }
                    let drops = LockIsolated(0)
                    manager.connection(for: "second")?.onViewerUnavailable = { drops.withValue { $0 += 1 } }
                    await manager.reconnect(to: "first")
                    try await wait { manager.allViewersConnected && relay.opens["first"]?[.host] == 2 }
                    #expect(relay.opens["second"]?[.host] == 1 && relay.opens["second"]?[.viewer] == 1)
                    #expect(drops.value == 0)
                }
            }
        }
    }

    /// One FIFO models registration, lost handshake frames and stale socket closes.
    @MainActor
    final private class HandshakeRelay {
        enum Failure: Sendable { case hello, registration, acknowledgement, presence, viewerAcknowledgement, viewerRegistrationRejected }
        private enum Event: Sendable {
            case open(String, DeviceType, WebSocket)
            case frame(String, DeviceType, WebSocket, Data)
            case close(String, DeviceType, WebSocket)
        }

        private struct Endpoint {
            let socket: WebSocket
            let id = UUID()
            var registered = false
        }

        private struct Key {
            let publicKey: String
            let id: String
            let name: String
        }

        let app: Application
        private(set) var url: URL
        private let continuation: AsyncStream<Event>.Continuation
        private var worker: Task<Void, Never>?
        private var endpoints: [String: [DeviceType: Endpoint]] = [:]
        private var keys: [String: [DeviceType: Key]] = [:]
        var opens: [String: [DeviceType: Int]] = [:]
        var registrations: [String: [DeviceType: Int]] = [:]
        var stateRequests: [String: Int] = [:]
        var pushTokens: [String: [String]] = [:]
        var failures: [String: Failure] = [:]
        var legacy = false
        var discarded = 0
        var hosts: [ConnectedViewer] = []
        var viewers: [ViewerRelayClient] = []
        var managers: [ViewerConnectionManager] = []
        var hostManagers: [ConnectedViewerManager] = []

        private init(app: Application, url: URL, continuation: AsyncStream<Event>.Continuation) {
            self.app = app
            self.url = url
            self.continuation = continuation
        }

        static func start() async throws -> HandshakeRelay {
            let (stream, continuation) = AsyncStream<Event>.makeStream()
            let app = try await Application.make(.testing)
            app.webSocket("api", "ws") { req, socket in
                guard let pair = req.query[String.self, at: "pairId"], let role = req.query[String.self, at: "deviceType"], let type = DeviceType(rawValue: role) else { return }
                continuation.yield(.open(pair, type, socket))
                socket.onText { socket, value in continuation.yield(.frame(pair, type, socket, Data(value.utf8))) }
                socket.onBinary { socket, value in continuation.yield(.frame(pair, type, socket, Data(value.readableBytesView))) }
                socket.onClose.whenComplete { _ in continuation.yield(.close(pair, type, socket)) }
            }
            try await app.asyncBoot()
            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let port = try #require(app.http.server.shared.localAddress?.port)
            let relay = try HandshakeRelay(app: app, url: #require(URL(string: "ws://127.0.0.1:\(port)")), continuation: continuation)
            relay.worker = Task { [weak relay] in
                for await event in stream {
                    guard !Task.isCancelled, let relay else { return }
                    do { try await relay.consume(event) }
                    catch let error as ChannelError where error == .ioOnClosedChannel || error == .alreadyClosed { continue }
                    catch { Issue.record("Fixture frame failed: \(error)") }
                }
            }
            return relay
        }

        func connectPair(_ id: String) async throws -> (host: ConnectedViewer, viewer: ViewerRelayClient) {
            let h = E2EEService(keyPair: .generateNew())
            let v = E2EEService(keyPair: .generateNew())
            let host = await connectHost(id, crypto: h, viewer: v)
            let viewer = ViewerRelayClient(handshakeRetryInterval: .milliseconds(150))
            viewers.append(viewer)
            await viewer.connect(serverURL: url, pairId: id, deviceId: "viewer", deviceName: "Viewer", publicKey: v.publicKey.base64EncodedString(), publicKeyId: v.keyId, e2eeService: v, partnerPublicKey: h.publicKey.base64EncodedString(), partnerPublicKeyId: h.keyId)
            return (host, viewer)
        }

        private func connectHost(_ id: String, crypto: E2EEService, viewer: E2EEService) async -> ConnectedViewer {
            let host = ConnectedViewer(pairedViewer: .init(id: id, deviceName: "Viewer", partnerPublicKey: viewer.publicKey.base64EncodedString(), partnerPublicKeyId: viewer.keyId), e2eeService: crypto, handshakeRetryInterval: .milliseconds(150))
            hosts.append(host)
            host.onSessionStateRequest = { [weak self] in
                await self?.snapshot(id) ?? .init(pairId: id, paneStates: [:])
            }
            await host.connect(serverURL: url, deviceId: "host", deviceName: "Host", username: "fixture", publicKey: crypto.publicKey.base64EncodedString(), publicKeyId: crypto.keyId)
            return host
        }

        private func snapshot(_ id: String) -> SessionStateMessage {
            stateRequests[id, default: 0] += 1
            return .init(pairId: id, paneStates: [:])
        }

        func connectManagedHosts(_ manager: ViewerConnectionManager) async throws -> [PairedHost] {
            let viewer = try #require(manager.pairingService)
            var bindings: [PairedHost] = []
            for id in ["first", "second"] {
                let crypto = E2EEService(keyPair: .generateNew())
                _ = await connectHost(id, crypto: crypto, viewer: viewer)
                bindings.append(.init(id: id, hostName: id, username: "fixture", partnerPublicKey: crypto.publicKey.base64EncodedString(), partnerPublicKeyId: crypto.keyId))
            }
            await manager.connectAll(pairedHosts: bindings, serverURL: url, deviceId: "viewer", deviceName: "Viewer")
            return bindings
        }

        func stop() async {
            for manager in hostManagers {
                await manager.disconnectAll()
            }
            for manager in managers {
                await manager.disconnectAll()
            }
            for viewer in viewers {
                await viewer.disconnect()
            }
            for host in hosts {
                await host.disconnect()
            }
            continuation.finish()
            worker?.cancel()
            await worker?.value
            await app.server.shutdown()
            do { try await app.asyncShutdown() } catch { Issue.record("Fixture shutdown failed: \(error)") }
        }

        func send(_ message: WebSocketMessage, pair: String, to type: DeviceType) async throws {
            guard let socket = endpoints[pair]?[type]?.socket, !socket.isClosed else { return }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try await socket.send(raw: encoder.encode(message), opcode: .text)
        }

        private func consume(_ event: Event) async throws {
            switch event {
            case let .open(pair, type, socket):
                let previous = endpoints[pair]?[type]?.socket
                endpoints[pair, default: [:]][type] = .init(socket: socket)
                opens[pair, default: [:]][type, default: 0] += 1
                if let previous, !previous.isClosed {
                    try await previous.close()
                }
            case let .close(pair, type, socket):
                guard endpoints[pair]?[type]?.socket === socket else { return }
                endpoints[pair]?[type] = nil
                try await send(type == .host ? .hostDisconnected : .viewerDisconnected, pair: pair, to: type == .host ? .viewer : .host)
            case let .frame(pair, type, socket, data):
                guard endpoints[pair]?[type]?.socket === socket else { return }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let message = try decoder.decode(WebSocketMessage.self, from: data)
                switch message {
                case let .registerHost(r):
                    keys[pair, default: [:]][type] = .init(publicKey: r.publicKey, id: r.publicKeyId, name: r.deviceName)
                    try await register(pair, type: type)
                case let .registerViewer(r):
                    keys[pair, default: [:]][type] = .init(publicKey: r.publicKey, id: r.publicKeyId, name: r.deviceName)
                    try await register(pair, type: type)
                case .ping:
                    try await send(.pong, pair: pair, to: type)
                case .requestSessionState:
                    stateRequests[pair, default: 0] += 1
                    try await send(message, pair: pair, to: .host)
                case let .registerPushToken(registration):
                    pushTokens[pair, default: []].append(registration.deviceToken)
                case .encrypted:
                    if failures[pair] == .hello {
                        discarded += 1
                    } else {
                        try await send(message, pair: pair, to: type == .host ? .viewer : .host)
                    }
                default: break
                }
            }
        }

        private func register(_ pair: String, type: DeviceType) async throws {
            registrations[pair, default: [:]][type, default: 0] += 1
            endpoints[pair]?[type]?.registered = true
            guard failures[pair] != .registration else { return }
            if type == .viewer, failures[pair] == .viewerRegistrationRejected {
                try await send(.viewerRegistered(.init(success: false, error: "Registration rejected")), pair: pair, to: type)
                return
            }
            let peer: DeviceType = type == .host ? .viewer : .host
            let key = keys[pair]?[peer]
            if type == .host, failures[pair] != .acknowledgement {
                try await send(.hostRegistered(.init(success: true, viewerDeviceName: key?.name, viewerPublicKey: key?.publicKey, viewerPublicKeyId: key?.id)), pair: pair, to: type)
            } else if type == .viewer, failures[pair] != .acknowledgement, failures[pair] != .viewerAcknowledgement {
                try await send(.viewerRegistered(.init(success: true, hostDeviceName: key?.name, hostPublicKey: key?.publicKey, hostPublicKeyId: key?.id)), pair: pair, to: type)
            }
            guard failures[pair] != .presence else { return }
            for role in [DeviceType.host, .viewer] {
                guard let endpoint = endpoints[pair]?[role], endpoint.registered, let key = keys[pair]?[role] else { continue }
                let hello = ViewerConnectedMessage(publicKey: key.publicKey, publicKeyId: key.id, deviceName: key.name, connectionID: legacy ? nil : endpoint.id)
                try await send(role == .host ? .hostConnected(hello) : .viewerConnected(hello), pair: pair, to: role == .host ? .viewer : .host)
            }
        }
    }
#endif

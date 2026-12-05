import ConcurrencyExtras
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxCommon

struct RelaySpeedTestClientTests {
    @Test(arguments: [
        ("wss://relay.example/base/", "https://relay.example/base/api/speed-test"),
        (" ws://127.0.0.1:1234/ ", "http://127.0.0.1:1234/api/speed-test"),
        ("https://relay.example", "https://relay.example/api/speed-test"),
    ])
    func endpoints(_ value: (String, String)) throws {
        #expect(try RelaySpeedTestClient.endpoint(value.0).absoluteString == value.1)
    }

    @Test(arguments: ["file:///tmp/relay", "wss://user:password@relay.example", "wss://relay.example?token=x", "wss://relay.example/#fragment"])
    func invalidEndpoints(server: String) {
        #expect(throws: (any Error).self) { try RelaySpeedTestClient.endpoint(server) }
    }

    @Test("Authenticated probes reject insecure remote transport before sending anything")
    func secureCredentials() async throws {
        let credentials = RelayCredentials(load: { _, _, _ in "fixture" }, save: { _, _, _, _ in }, delete: { _, _, _ in })
        do {
            _ = try await RelaySpeedTestClient.measure(server: "ws://relay.example", pairedHostIDs: [], credentials: credentials, progress: { _ in })
            Issue.record("An authenticated probe must require TLS")
        } catch let error as RelayAccessFailure {
            #expect(error.code == .accessDenied)
        }
    }

    @Test("Viewer probes use a paired credential when there is no account key")
    func viewerCredentials() async throws {
        let scopes = LockIsolated<[String]>([])
        let credentials = RelayCredentials(load: { _, pair, role in
            scopes.withValue { $0.append(pair.map { $0 + ":" + (role ?? "") } ?? "account") }
            return pair == "paired" ? "fixture" : nil
        }, save: { _, _, _, _ in }, delete: { _, _, _ in })
        do {
            _ = try await RelaySpeedTestClient.measure(server: "ws://relay.example", pairedHostIDs: ["missing", "paired"], credentials: credentials, progress: { _ in })
            Issue.record("Paired credentials must require secure transport too")
        } catch let error as RelayAccessFailure {
            #expect(error.code == .accessDenied)
        }
        #expect(scopes.value == ["account", "missing:viewer", "paired:viewer"])
    }

    @Test("Untrusted configurations cannot increase the test's memory or traffic budget")
    func boundedProtocol() {
        #expect(RelaySpeedTestConfiguration().isSupported)
        for config in [
            RelaySpeedTestConfiguration(version: 2),
            .init(payloadBytes: 0), .init(payloadBytes: 8 << 20),
            .init(chunkBytes: 0), .init(chunkBytes: 512 << 10),
            .init(payloadBytes: 123, chunkBytes: 7),
        ] {
            #expect(!config.isSupported)
        }
    }
}

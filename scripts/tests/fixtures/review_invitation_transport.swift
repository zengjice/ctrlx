import Foundation

struct RelayAccessFailure: Error {
    enum Code { case accessDenied }
    let code: Code
    let message: String
}

enum PairingError: Error {
    case invalidURL, encryptionNotAvailable
}

typealias HostPairingError = PairingError

struct PairingCompletion: Encodable {
    let pairingCode: String
    let deviceId: String
    let deviceName: String
    let publicKey: String
    let publicKeyId: String
}

struct RelayCredentials {
    // PRODUCTION_TRANSPORT
}

struct Settings {
    var externalServerURL: String
    let deviceId = "fixture-device"
    let deviceName = "Fixture Viewer"
}

struct EncryptionFixture {
    let publicKey = Data([1])
    let keyId = "fixture-key"
}

struct DeviceNameFixture {
    func current() -> String {
        "Fixture Viewer"
    }
}

@MainActor
final class PairingProbe {
    let settings: Settings
    let e2eeService: EncryptionFixture? = .init()
    let deviceNameClient = DeviceNameFixture()
    var sentRequests = 0

    init(server: String) {
        settings = Settings(externalServerURL: server)
    }

    // PRODUCTION_METHODS
}

@main
struct TransportScenarios {
    @MainActor
    static func main() async {
        let invitation = String(repeating: "AB", count: 32)
        let scenarios = [
            ("ws://relay.local", invitation, true),
            ("ws://192.168.1.50:8080", invitation, true),
            ("wss://relay.example", invitation, false),
            ("ws://127.0.0.1:8841", invitation, false),
            ("ws://localhost:8841", invitation, false),
            ("ws://[::1]:8841", invitation, false),
            ("ws://relay.local", "ABCDEF", false),
        ]
        for platform in ["iOS", "Mac"] {
            for (server, code, blocked) in scenarios {
                let probe = PairingProbe(server: server)
                do {
                    if platform == "iOS" {
                        try await probe.completePairing(code: code, serverURL: server)
                    } else {
                        try await probe.completePairing(code: code)
                    }
                    precondition(!blocked, "\(platform) sent an invitation to \(server)")
                } catch {
                    precondition(blocked && error is RelayAccessFailure, "\(platform): \(error)")
                }
                precondition(probe.sentRequests == (blocked ? 0 : 1))
            }
        }
        print("PASS: 14 Viewer transport scenarios")
    }
}

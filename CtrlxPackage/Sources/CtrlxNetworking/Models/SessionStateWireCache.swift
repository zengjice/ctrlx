import Crypto
import Foundation

/// Versioned replacement of changed fields/panes, used only inside the v2
/// encrypted transport. Unrecognized/missing bases require a full snapshot.
public struct SessionStateWireCache: Sendable {
    private static let magic = Data([0x43, 0x58, 0x53, 0x32])
    private struct State: Codable, Sendable {
        var fields: [String: Data]
        var panes: [String: Data]
        var id: String {
            get throws { try Self.digest(self) }
        }

        static func digest(_ state: State) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try SHA256.hash(data: encoder.encode(state)).map { String(format: "%02x", $0) }.joined()
        }
    }

    private struct Patch: Codable {
        let base: String
        let revision: String
        let fields: [String: Data]
        let removedFields: [String]
        let panes: [String: Data]
        let removedPanes: [String]
    }

    private var state: State?
    public init() { }
    public mutating func reset() {
        state = nil
    }

    public mutating func encodeSnapshot(_ json: Data) throws -> Data {
        let next = try Self.parse(json)
        defer { state = next }
        guard let state else { return json }
        let patch = try Patch(
            base: state.id,
            revision: next.id,
            fields: next.fields.filter { state.fields[$0.key] != $0.value },
            removedFields: state.fields.keys.filter { next.fields[$0] == nil },
            panes: next.panes.filter { state.panes[$0.key] != $0.value },
            removedPanes: state.panes.keys.filter { next.panes[$0] == nil }
        )
        let encoded = try JSONEncoder().encode(patch)
        return encoded.count + Self.magic.count < json.count ? Self.magic + encoded : json
    }

    public mutating func decode(_ data: Data) throws -> Data {
        if data.starts(with: Self.magic) {
            let patch = try JSONDecoder().decode(Patch.self, from: data.dropFirst(Self.magic.count))
            guard var next = state, try next.id == patch.base else { throw RelayTransportError.missingBase }
            for field in patch.removedFields {
                next.fields.removeValue(forKey: field)
            }
            for pane in patch.removedPanes {
                next.panes.removeValue(forKey: pane)
            }
            next.fields.merge(patch.fields) { _, new in new }
            next.panes.merge(patch.panes) { _, new in new }
            guard try next.id == patch.revision else { throw RelayTransportError.missingBase }
            let full = try Self.json(next)
            guard full.count <= RelayPlaintextCodec.maximumBytes else { throw RelayTransportError.overflow }
            state = next
            return full
        }
        struct Header: Decodable { let type: String }
        if try JSONDecoder().decode(Header.self, from: data).type == "sessionState" {
            state = try Self.parse(data)
        }
        return data
    }

    private static func parse(_ data: Data) throws -> State {
        guard
            data.count <= RelayPlaintextCodec.maximumBytes,
            let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], root["type"] as? String == "sessionState",
            var fields = root["payload"] as? [String: Any], let panes = fields.removeValue(forKey: "paneStates") as? [String: Any]
        else { throw RelayTransportError.invalidFrame }
        func encode(_ fields: [String: Any]) throws -> [String: Data] {
            try fields.mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]) }
        }
        return try State(fields: encode(fields), panes: encode(panes))
    }

    private static func json(_ state: State) throws -> Data {
        var fields = try state.fields.mapValues { try JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
        fields["paneStates"] = try state.panes.mapValues { try JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
        return try JSONSerialization.data(withJSONObject: ["type": "sessionState", "payload": fields], options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

import CtrlxNetworking
import Foundation

@MainActor
final class RelayReadCache {
    private var entries: [(key: String, content: ConditionalReadResponse, bytes: Int)] = []
    func get(_ key: String?) -> ConditionalReadResponse? {
        guard let key else { return nil }
        return entries.first { $0.key == key }?.content
    }

    func store(_ response: CommandResponseMessage, for key: String?) {
        guard let key, let content = ConditionalReadResponse(response), let bytes = try? JSONEncoder().encode(content).count else { return }
        entries.removeAll { $0.key == key }
        guard bytes <= RelayPayloadLimits.maxWebSocketFrameBytes else { return }
        while entries.count >= 16 || entries.reduce(0, { $0 + $1.bytes }) + bytes > 4 * RelayPayloadLimits.maxWebSocketFrameBytes {
            entries.removeFirst()
        }
        entries.append((key, content, bytes))
    }

    func reset() {
        entries.removeAll()
    }
}

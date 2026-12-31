import CtrlxServerCore
import CtrlxNetworking
import Foundation

/// Output is an editable proposal only. Never deserialize model content into a
/// full Bot configuration (which includes workspace, engine, schedule and ID).
package struct OrbiterSuggestion: Decodable, Equatable, Sendable {
    package let name: String
    package let instructions: String
    package let topic: String
    package let materials: [String]

    package static let format = #"[CtrlX Bot: {"name":"…","instructions":"…","topic":"stable short topic","materials":["source or comparison rule"]}]"#

    package static func parse(_ answer: String) -> Self? {
        let prefix = "[CtrlX Bot: "
        guard
            answer.contains(prefix),
            let line = answer.split(separator: "\n").last, line.hasPrefix(prefix), line.last == "]", line.utf8.count <= 8_192,
            let item = try? JSONDecoder().decode(Self.self, from: Data(line.dropFirst(prefix.count).dropLast().utf8)),
            !item.name.isEmpty, !item.instructions.isEmpty, !item.key.isEmpty,
            item.name.utf8.count <= 128, item.topic.utf8.count <= 128, item.materials.count <= 16 else { return nil }
        return item
    }

    package var key: String {
        topic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    package static func draft(from message: AgentMessage, engine: String, providerID: String?) throws -> OrbiterBot {
        guard let answer = message.verifiedBotReply else { throw AgentWorkflowError("Save only a verified, successful reply.") }
        let source = message.summaryOf ?? message.retryRootID ?? message.retryOf ?? message.id
        var result = OrbiterBot(id: source)
        result.sourceMessageID = source
        result.engine = engine
        result.providerID = providerID
        if let proposal = parse(answer) {
            result.name = proposal.name
            result.instructions = proposal.instructions
            result.materials = proposal.materials
            result.topic = proposal.key
        }
        return result
    }
}

package struct OrbiterSuggestionPolicy: Equatable, Sendable {
    package let saved: Set<UUID>
    package let excluded: Set<String>
    package let main: Bool

    package init(index: OrbiterIndex?, main: Bool) {
        let bots = index?.agents.compactMap(\.bot) ?? []
        self.saved = Set(bots.compactMap(\.sourceMessageID))
        self.excluded = (index?.dismissedBotTopics ?? []).union(bots.compactMap(\.topic)).union(bots.map { $0.name.lowercased() })
        self.main = main
    }

    package func actions(for message: AgentMessage) -> [RichChatMessage.Action] {
        guard let answer = message.verifiedBotReply, !saved.contains(message.summaryOf ?? message.retryRootID ?? message.retryOf ?? message.id) else { return [] }
        var actions: [RichChatMessage.Action] = [.init(id: "save-bot", title: "Save as Orbiter…")]
        if
            main, let proposal = OrbiterSuggestion.parse(answer), !excluded.contains(proposal.key), !excluded.contains(proposal.name.lowercased()),
            message.summaryOf != nil || message.delegations?.isEmpty != false {
            actions.append(.init(id: "preview-bot", title: proposal.name))
            actions.append(.init(id: "dismiss-bot", title: "Not now"))
        }
        return actions
    }
}

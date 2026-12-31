import CtrlxServerCore
import CtrlxCore
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

package struct OrbiterDraft: Codable, Equatable, Sendable {
    package var id = UUID()
    package var title = ""
    package var goal = ""
    package var source = ""
    package var materials = ""
    package var directory = "~/"

    package init(
        id: UUID = UUID(),
        title: String = "",
        goal: String = "",
        source: String = "",
        materials: String = "",
        directory: String = "~/"
    ) {
        self.id = id
        self.title = title
        self.goal = goal
        self.source = source
        self.materials = materials
        self.directory = directory
    }

    package func validate() throws {
        try validateDestination()
        guard
            !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            (goal + source + materials).utf8.count <= 32_000 else {
            throw AgentWorkflowError("Enter an initial message. Selected text must fit within 32 KB.")
        }
    }

    package func validateDestination() throws {
        guard
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            title.utf8.count <= 128, !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentWorkflowError("Enter a short Orbiter name without line breaks or control characters.")
        }
        guard RoomDirectoryPath.isValid(directory) else { throw AgentWorkflowError("Choose an absolute project directory or ~/… on this Mac.") }
    }
}

package struct OrbiterCreation: Codable, Equatable, Sendable {
    package let id: UUID
    package let title: String
    package let directory: String
    package let pluginID: String
    package let providerID: String?
    package var modelSelection: AgentModelSelection? = nil
    package var requestedModelSelection: AgentModelSelection? = nil
    package let forkSource: AgentWorkflowInstance?
    /// Only a targeted Orbie request can copy a working Agent's conversation.
    package var orbieForkCaller: AgentID? = nil
    package var initialInput: String? = nil
    package var vocabularyTask: VocabularyOrbiterTask? = nil
    package var delegatedMessageID: UUID?
}

/// Legacy conversations and isolated preset runs keep their original IDs.
/// Only a confirmed profile is a contact in the Bot picker.
package struct OrbiterRecord: Codable, Equatable, Sendable, Identifiable {
    package var bot: OrbiterBot?
    package var nextRun: Date?
    package var scheduledMessageID: UUID?
    package var scheduledChangesOnly: Bool?
    package var scheduledManualTrigger: Bool?
    package var scheduleNoticePending: Bool?
    package var scheduleIssue: String?
    package var baseline: String?
    package var baselineMessageID: UUID?
    package var vocabularyBotID: UUID?
    package var directCollection: OrbiterCreation?
    package var collectionIssue: String?
    package var agentID: AgentID?
    package var creation: OrbiterCreation?
    /// Set only on proof that neither a native Fork nor a tab was created.
    package var forkNotStarted: Bool?
    package var binding: AgentWorkflowInstance?
    package var pane: WorkspacePaneIdentity?
    package var sourceAgentID: AgentID?
    package var materialsDirectories: [String] = []
    package var messageIDs: [UUID] = []
    package var legacyRunIDs: [UUID]? = nil
    package var draft = ""

    package var id: String {
        if let bot {
            return bot.conversationID
        }
        if let agentID {
            return "\(agentID.hostID.uuidString)/\(agentID.paneID.uuidString)"
        }
        return "creation/\(creation?.id.uuidString ?? "missing")"
    }

    package var previousChatIDs: [String]?

    package mutating func retainChatID(_ previous: String) {
        guard previous != id, previousChatIDs?.contains(previous) != true else { return }
        previousChatIDs = (previousChatIDs ?? []) + [previous]
    }

    package var title: String {
        bot?.displayName ?? binding?.displayName ?? creation?.title ?? "Unavailable Orbiter"
    }

    package var directory: String {
        bot?.directory ?? binding?.workingDirectory ?? creation?.directory ?? ""
    }

    package func authorizesFolderTrust(
        messageID: UUID,
        botRevision: Int?,
        original: AgentWorkflowInstance,
        process: AgentProcessBinding
    ) -> Bool {
        guard
            messageIDs.last == messageID,
            bot?.revision == botRevision,
            agentID == original.agentID,
            !original.conversationID.isEmpty,
            let binding,
            binding.hostID == original.hostID,
            binding.pluginID == original.pluginID,
            binding.workspacePane.isSamePane(as: original.workspacePane),
            AgentFolderTrustPath.matches(binding.workingDirectory, original.workingDirectory),
            binding.matchesProcess(original) || process.matches(binding),
            binding.conversationID.isEmpty || binding.matchesConversation(original) else { return false }
        if let pane, !original.workspacePane.isSamePane(as: pane) {
            return false
        }
        if let creation {
            guard
                creation.pluginID == original.pluginID,
                AgentFolderTrustPath.matches(creation.directory, original.workingDirectory) else { return false }
        }
        if let bot {
            guard
                bot.effectiveState == .active,
                bot.engine == original.pluginID,
                AgentFolderTrustPath.matches(bot.directory, original.workingDirectory) else { return false }
        }
        return true
    }
}

package struct OrbiterIndex: Codable, Equatable, Sendable {
    package var dismissedBotTopics: Set<String>?
    package var schemaVersion = 2
    package let hostID: UUID
    package var draft = OrbiterDraft()
    package var agents: [OrbiterRecord] = []
}

package actor OrbiterStore {
    package nonisolated let paths: CtrlxPaths
    private let hostID: UUID
    package init(paths: CtrlxPaths, hostID: UUID) {
        self.paths = paths
        self.hostID = hostID
    }

    package func load() throws -> OrbiterIndex {
        guard FileManager.default.fileExists(atPath: paths.orbiterIndex.path) else { return .init(hostID: hostID) }
        let data = try Data(contentsOf: paths.orbiterIndex)
        let version = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let index: OrbiterIndex
        if version?["schemaVersion"] as? Int == 1 {
            let old = try JSONDecoder().decode(LegacyOrbiterIndex.self, from: data)
            guard old.hostID == hostID else { throw AgentWorkflowError("Orbiters belong to another Host.") }
            var converted = OrbiterIndex(hostID: hostID, draft: old.draft)
            for task in old.tasks {
                let identity = task.agentID(hostID: hostID)
                let record = OrbiterRecord(
                    agentID: identity,
                    creation: .init(id: task.id, title: task.title, directory: task.directory, pluginID: task.pluginID, providerID: task.providerID, forkSource: task.forkSource),
                    binding: task.binding,
                    pane: task.pane,
                    sourceAgentID: task.forkSource?.agentID,
                    materialsDirectories: [paths.orbiterDirectory(task.id).path],
                    legacyRunIDs: task.runIDs + [task.pendingRunID].compactMap { $0 }.filter { !task.runIDs.contains($0) },
                    draft: task.draft
                )
                if let identity, let i = converted.agents.firstIndex(where: { $0.agentID == identity }) {
                    converted.agents[i].materialsDirectories += record.materialsDirectories
                    let previous = converted.agents[i].legacyRunIDs ?? []
                    converted.agents[i].legacyRunIDs = previous + (record.legacyRunIDs ?? []).filter { !previous.contains($0) }
                    if !task.draft.isEmpty {
                        converted.agents[i].draft += "\n\n" + task.draft
                    }
                } else {
                    converted.agents.append(record)
                }
            }
            index = converted
        } else {
            index = try JSONDecoder().decode(OrbiterIndex.self, from: data)
        }
        try validate(index)
        return index
    }

    package func save(_ index: OrbiterIndex) throws {
        try validate(index)
        try FileManager.default.createDirectory(at: paths.orbieStateRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if FileManager.default.fileExists(atPath: paths.orbiterIndex.path) {
            let backup = paths.orbiterIndex.appendingPathExtension("pre-3fix.backup")
            if !FileManager.default.fileExists(atPath: backup.path) {
                try FileManager.default.copyItem(at: paths.orbiterIndex, to: backup)
            }
        }
        try JSONEncoder().encode(index).write(to: paths.orbiterIndex, options: .atomic)
    }

    package func prepareMaterials(_ creation: OrbiterCreation, text: String) throws -> String {
        let directory = paths.orbiterDirectory(creation.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("CONTEXT.md")
        if !FileManager.default.fileExists(atPath: file.path) {
            try Data(text.utf8).write(to: file, options: .withoutOverwriting)
        }
        if let task = creation.vocabularyTask {
            guard task.version == 1, creation.directory == directory.path else { throw AgentWorkflowError("Invalid vocabulary preset workspace or version.") }
            _ = try task.input.expectedCollection()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            for (name, data) in try [
                ("AGENTS.md", Data(VocabularyOrbiterTask.instructions.utf8)),
                ("CLAUDE.md", Data(VocabularyOrbiterTask.instructions.utf8)),
                ("INPUT.json", encoder.encode(task.input)),
            ] {
                let target = directory.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: target.path) {
                    let values = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard
                        values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == data.count,
                        try Data(contentsOf: target) == data else { throw AgentWorkflowError("Vocabulary preset materials changed. They were preserved; start a new collection request.") }
                } else {
                    try data.write(to: target, options: .withoutOverwriting)
                }
            }
        }
        return directory.path
    }

    package func botDirectory(_ id: UUID) throws -> String {
        let folder = paths.orbiterDirectory(id).appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder.path
    }

    package func materialsDirectory(_ id: UUID) -> String {
        paths.orbiterDirectory(id).path
    }

    package func vocabularyProposal(_ creation: OrbiterCreation) throws -> VocabularyCollection {
        guard let task = creation.vocabularyTask, task.version == 1 else { throw AgentWorkflowError("This is not a supported vocabulary preset task.") }
        let directory = paths.orbiterDirectory(creation.id)
        let report = directory.appendingPathComponent("RESULT.md")
        let reportValues = try report.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard
            reportValues.isRegularFile == true, reportValues.isSymbolicLink != true,
            let size = reportValues.fileSize, (1...65_536).contains(size) else {
            throw VocabularyError("The vocabulary task must produce a regular, nonempty RESULT.md up to 64 KiB.")
        }
        let file = directory.appendingPathComponent("COLLECTION.json")
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw VocabularyError("The vocabulary result must be a regular COLLECTION.json file.") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: VocabularyOrbiterTask.maximumResultBytes + 1) ?? Data()
        guard data.count <= VocabularyOrbiterTask.maximumResultBytes else { throw VocabularyError("The vocabulary result exceeds 64 KiB.") }
        let proposal = try JSONDecoder().decode(VocabularyCollection.self, from: data)
        try task.input.validate(proposal)
        return proposal
    }

    package func authorizesFolderTrust(
        messageID: UUID,
        botRevision: Int?,
        original: AgentWorkflowInstance,
        process: AgentProcessBinding
    ) throws -> Bool {
        let index = try load()
        let matches = index.agents.filter {
            $0.authorizesFolderTrust(messageID: messageID, botRevision: botRevision, original: original, process: process)
        }
        return matches.count == 1
    }

    private func validate(_ index: OrbiterIndex) throws {
        guard
            index.schemaVersion == 2, index.hostID == hostID,
            Set(index.agents.map(\.id)).count == index.agents.count,
            index.agents.filter({ $0.bot?.kind == .vocabulary && $0.bot?.effectiveState != .deleted }).count <= 1,
            index.agents.allSatisfy({ record in
                (record.agentID != nil || record.creation != nil || record.bot != nil)
                    && (record.agentID.map { $0.hostID == hostID } ?? true)
                    && (record.binding.map { $0.agentID == record.agentID } ?? true)
            }) else { throw AgentWorkflowError("The Orbiter index is invalid. Its data has been preserved.") }
    }
}

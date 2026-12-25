import CtrlxCommon
import CtrlxNetworking
import CtrlxPluginProtocol
import Foundation

struct OrbiterDraft: Codable, Equatable, Sendable {
    var id = UUID()
    var title = ""
    var goal = ""
    var source = ""
    var materials = ""
    var directory = "~/"

    func validate() throws {
        try validateDestination()
        guard
            !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            (goal + source + materials).utf8.count <= 32_000 else {
            throw AgentWorkflowError("Enter an initial message. Selected text must fit within 32 KB.")
        }
    }

    func validateDestination() throws {
        guard
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            title.utf8.count <= 128, !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AgentWorkflowError("Enter a short Orbiter name without line breaks or control characters.")
        }
        guard RoomDirectoryPath.isValid(directory) else { throw AgentWorkflowError("Choose an absolute project directory or ~/… on this Mac.") }
    }
}

struct OrbiterCreation: Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let directory: String
    let pluginID: String
    let providerID: String?
    var modelSelection: AgentModelSelection? = nil
    var requestedModelSelection: AgentModelSelection? = nil
    let forkSource: AgentWorkflowInstance?
    /// Only a targeted Orbie request can copy a working Agent's conversation.
    var orbieForkCaller: AgentID? = nil
    var initialInput: String? = nil
    var vocabularyTask: VocabularyOrbiterTask? = nil
    var delegatedMessageID: UUID?
}

/// Legacy conversations and isolated preset runs keep their original IDs.
/// Only a confirmed profile is a contact in the Bot picker.
struct OrbiterRecord: Codable, Equatable, Sendable, Identifiable {
    var bot: OrbiterBot?
    var nextRun: Date?
    var scheduledMessageID: UUID?
    var scheduledChangesOnly: Bool?
    var scheduledManualTrigger: Bool?
    var scheduleNoticePending: Bool?
    var scheduleIssue: String?
    var baseline: String?
    var baselineMessageID: UUID?
    var vocabularyBotID: UUID?
    var directCollection: OrbiterCreation?
    var collectionIssue: String?
    var agentID: AgentID?
    var creation: OrbiterCreation?
    /// Set only on proof that neither a native Fork nor a tab was created.
    var forkNotStarted: Bool?
    var binding: AgentWorkflowInstance?
    var pane: WorkspacePaneIdentity?
    var sourceAgentID: AgentID?
    var materialsDirectories: [String] = []
    var messageIDs: [UUID] = []
    var legacyRunIDs: [UUID]? = nil
    var draft = ""

    var id: String {
        if let bot {
            return bot.conversationID
        }
        if let agentID {
            return "\(agentID.hostID.uuidString)/\(agentID.paneID.uuidString)"
        }
        return "creation/\(creation?.id.uuidString ?? "missing")"
    }

    var previousChatIDs: [String]?

    mutating func retainChatID(_ previous: String) {
        guard previous != id, previousChatIDs?.contains(previous) != true else { return }
        previousChatIDs = (previousChatIDs ?? []) + [previous]
    }

    var title: String {
        bot?.displayName ?? binding?.displayName ?? creation?.title ?? "Unavailable Orbiter"
    }

    var directory: String {
        bot?.directory ?? binding?.workingDirectory ?? creation?.directory ?? ""
    }

    func authorizesFolderTrust(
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

struct OrbiterIndex: Codable, Equatable, Sendable {
    var dismissedBotTopics: Set<String>?
    var schemaVersion = 2
    let hostID: UUID
    var draft = OrbiterDraft()
    var agents: [OrbiterRecord] = []
}

actor OrbiterStore {
    let paths: CtrlxPaths
    private let hostID: UUID
    init(paths: CtrlxPaths, hostID: UUID) {
        self.paths = paths
        self.hostID = hostID
    }

    func load() throws -> OrbiterIndex {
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

    func save(_ index: OrbiterIndex) throws {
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

    func prepareMaterials(_ creation: OrbiterCreation, text: String) throws -> String {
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

    func botDirectory(_ id: UUID) throws -> String {
        let folder = paths.orbiterDirectory(id).appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder.path
    }

    func materialsDirectory(_ id: UUID) -> String {
        paths.orbiterDirectory(id).path
    }

    func vocabularyProposal(_ creation: OrbiterCreation) throws -> VocabularyCollection {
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

    func authorizesFolderTrust(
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

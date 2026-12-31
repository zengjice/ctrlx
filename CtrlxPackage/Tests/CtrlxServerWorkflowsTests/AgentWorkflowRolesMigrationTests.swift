@testable import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentWorkflowRolesMigrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_ROLE_LEDGER"] != nil))
    func savedLocalWorkflowsMigrateInAnIsolatedLedger() async throws {
        let source = try #require(ProcessInfo.processInfo.environment["CTRLX_WORKFLOW_ROLE_LEDGER"])
        let bytes = try Data(contentsOf: URL(fileURLWithPath: source))
        let before = try JSONDecoder().decode(AgentWorkflowArchive.self, from: bytes)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ctrlx-role-migration-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("ledger.json")
        try bytes.write(to: file, options: .atomic)
        let migrated = try await AgentWorkflowStore(fileURL: file, hostID: before.hostID).snapshot()
        #expect(migrated.definitions.count == before.definitions.count)
        #expect(migrated.definitions.allSatisfy { definition in
            guard let previous = before.definitions.first(where: { $0.id == definition.id }) else { return false }
            return definition.usesRoles == true && Set(definition.agents.map(\.name)) == ["Developer", "Reviewer"]
                && definition.nodes == previous.nodes && definition.edges == previous.edges
                && definition.loop == previous.loop && definition.agentTargets == previous.agentTargets
                && definition.revision == previous.revision + 1
        })
        #expect(migrated.runs.allSatisfy { run in
            before.runs.first { $0.id == run.id }?.definition == run.definition
        })
        #expect(FileManager.default.fileExists(atPath: file.appendingPathExtension("schema-\(before.schemaVersion).backup").path))
        let reloaded = try await AgentWorkflowStore(fileURL: file, hostID: before.hostID).snapshot()
        #expect(reloaded.definitions == migrated.definitions)
        print("Verified role migration for \(migrated.definitions.count) saved configurations and preserved \(migrated.runs.count) run definitions in an isolated ledger.")
    }
}

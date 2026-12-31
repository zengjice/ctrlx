import CtrlxServerCore
import CtrlxServerWorkflows
import Foundation

extension AppCoordinator {
    package func saveTmuxConfigurationForNextLaunch(_ draft: TmuxSettingsDraft) async throws -> TmuxSettingsDraft {
        let configuration = try await draft.validated()
        settings.saveTmuxConfigurationForNextLaunch(configuration)
        return configuration
    }
}

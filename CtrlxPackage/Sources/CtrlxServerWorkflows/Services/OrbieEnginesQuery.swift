import CtrlxServerCore
import Foundation

package struct OrbieEnginesQuery: Equatable, Sendable {
    package let includeModels: Bool
    package let pluginID: String?
    package let providerID: String?
    package let refresh: Bool

    package init(
        includeModels: Bool = false,
        pluginID: String? = nil,
        providerID: String? = nil,
        refresh: Bool = false
    ) {
        self.includeModels = includeModels
        self.pluginID = pluginID
        self.providerID = providerID
        self.refresh = refresh
    }
}

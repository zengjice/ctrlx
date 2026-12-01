import CtrlxServerFeature
import Foundation

/// One root for injected scripts, driver launch environments and test artifacts.
public enum E2ETemporaryDirectory {
    public static let path: String = {
        do {
            return try AppTemporaryDirectoryClient.liveValue.directory().path + "/"
        } catch {
            fatalError("Cannot initialize E2E temporary directory: \(error.localizedDescription)")
        }
    }()
}

import Foundation

package struct WorkspaceGitState: Codable, Equatable, Sendable {
    package struct File: Codable, Equatable, Sendable {
        package var path: String
        package var staged: Bool

        package init(path: String, staged: Bool) {
            self.path = path
            self.staged = staged
        }
    }

    package var directory: String
    package var view: String
    package var file: File?
    package var historyBranch: String?
    package var commitID: String?
    package var commitFile: String?
    package var stashID: String?
    package var stashFile: String?
    package var commitMessage: String

    package init(
        directory: String,
        view: String,
        file: File? = nil,
        historyBranch: String? = nil,
        commitID: String? = nil,
        commitFile: String? = nil,
        stashID: String? = nil,
        stashFile: String? = nil,
        commitMessage: String
    ) {
        self.directory = directory
        self.view = view
        self.file = file
        self.historyBranch = historyBranch
        self.commitID = commitID
        self.commitFile = commitFile
        self.stashID = stashID
        self.stashFile = stashFile
        self.commitMessage = commitMessage
    }
}

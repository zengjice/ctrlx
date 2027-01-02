import CtrlxCore
import CtrlxNetworking
import Dependencies
import DependenciesMacros
import Foundation

@DependencyClient
package struct AgentForkWorktreeClient: Sendable {
    package var inspect: @Sendable (_ directory: String) async throws -> AgentForkWorktree
    package var create: @Sendable (_ directory: String, _ request: ForkAgentSession.Worktree) async throws -> String
}

extension AgentForkWorktreeClient: DependencyKey {
    package static let liveValue = Self(
        inspect: { try await AgentForkWorktreeManager.shared.inspect($0) },
        create: { try await AgentForkWorktreeManager.shared.create($0, request: $1) }
    )
}

package actor AgentForkWorktreeManager {
    package static let shared = AgentForkWorktreeManager()
    @Dependency(ProcessRunner.self) private var processes

    package func inspect(_ directory: String) async throws -> AgentForkWorktree {
        try await inspect(directory, includeStatus: true)
    }

    private func inspect(_ directory: String, includeStatus: Bool) async throws -> AgentForkWorktree {
        let rootPath = try await gitCancellable(directory, ["rev-parse", "--show-toplevel"])
        let root = URL(fileURLWithPath: rootPath).resolvingSymlinksInPath().path
        let canonical = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        guard canonical == root || canonical.hasPrefix(root + "/") else {
            throw AgentForkError("The source folder is outside its Git worktree.")
        }
        let relative = canonical == root ? "" : String(canonical.dropFirst(root.count + 1))

        // Run independent read-only git queries concurrently after confirming
        // `directory` belongs to a Git repository; all probes stop immediately
        // if the parent task fails or is cancelled (R06).
        async let headTask = gitCancellable(directory, ["rev-parse", "--verify", "HEAD"])
        async let worktreesTask = gitCancellable(directory, ["worktree", "list", "--porcelain", "-z"])
        async let dirtyTask: String = includeStatus
            ? try await gitCancellable(root, ["status", "--porcelain", "--untracked-files=normal"])
            : ""

        let head = try await headTask
        let worktrees = try await worktreesTask
        let dirty = try await dirtyTask

        guard let primary = worktrees.split(separator: "\0").first(where: { $0.hasPrefix("worktree ") }) else {
            throw AgentForkError("Git did not return a primary worktree.")
        }
        return AgentForkWorktree(
            repositoryRoot: root,
            primaryRoot: URL(fileURLWithPath: String(primary.dropFirst("worktree ".count))).resolvingSymlinksInPath().path,
            head: head,
            relativeDirectory: relative,
            hasUncommittedChanges: !dirty.isEmpty
        )
    }

    package func create(_ directory: String, request: ForkAgentSession.Worktree) async throws -> String {
        guard AgentForkWorktree.isValidName(request.name) else {
            throw AgentForkError("Use a worktree name starting with a letter or number, followed by letters, numbers, ., _ or -.")
        }
        // Inspect repo root, HEAD, and primary worktree without running `git status`
        // twice: status is run right before directory creation / checkout once all
        // parallel branch and ignore-rule checks have settled (R08).
        let plan = try await inspect(directory, includeStatus: false)
        guard plan.head == request.expectedHead else {
            throw AgentForkError("Source HEAD changed. Refresh the worktree preview or reopen the form to review the new base commit.")
        }
        let path = plan.directory(name: request.name)
        let branch = request.name
        let files = FileManager.default
        guard !files.fileExists(atPath: path) else { throw AgentForkError("Worktree folder already exists: \(path). Choose a different name.") }

        // Run branch syntax, branch collision, and ignore-rule probes concurrently
        // on cancellable execution paths so any early failure aborts siblings promptly.
        async let refFormatTask = gitCancellable(plan.repositoryRoot, ["check-ref-format", "--branch", branch])
        async let existingBranchTask = runGitCancellable(plan.repositoryRoot, ["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"])
        async let ignoredTask = isWorktreeIgnored(in: plan.primaryRoot, name: request.name)

        _ = try await refFormatTask
        let existing = try await existingBranchTask
        guard existing.exitCode == 1 else {
            throw AgentForkError(existing.isSuccess ? "Branch already exists: \(branch). Choose a different name." : existing.stderrString)
        }
        let alreadyIgnored = try await ignoredTask

        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        guard parent.resolvingSymlinksInPath().path == plan.primaryRoot + "/.worktrees" else {
            throw AgentForkError("The .worktrees folder must not redirect outside the primary repository.")
        }
        if !alreadyIgnored {
            // Reject dirty working trees before creating `.worktrees` or editing `info/exclude`,
            // then re-verify both HEAD and status after the exclude write completes.
            if !request.allowUncommittedChanges {
                let dirty = try await gitCancellable(plan.repositoryRoot, ["status", "--porcelain", "--untracked-files=normal"])
                guard dirty.isEmpty else {
                    throw AgentForkError("The source has uncommitted or untracked files. Confirm that they will not be copied into the new worktree.")
                }
            }
            try files.createDirectory(at: parent, withIntermediateDirectories: true)
            try await ignoreWorktrees(in: plan.primaryRoot, name: request.name)
            try await reverifyBeforeCheckout(directory: directory, repositoryRoot: plan.repositoryRoot, request: request, includeStatus: true)
        } else {
            // All parallel probes have settled and no ignore-file mutation is needed:
            // run the single HEAD + working-tree status check immediately before
            // creating `.worktrees` and invoking `git worktree add` (R08).
            try await reverifyBeforeCheckout(directory: directory, repositoryRoot: plan.repositoryRoot, request: request, includeStatus: true)
            try files.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        do {
            _ = try await git(plan.repositoryRoot, ["worktree", "add", "-b", branch, "--", path, plan.head], timeout: 120)
            let target = plan.relativeDirectory.isEmpty ? path : (path as NSString).appendingPathComponent(plan.relativeDirectory)
            @Dependency(RoomDirectoryClient.self) var directories
            return try await directories.resolve(target)
        } catch {
            throw AgentForkError("Worktree creation did not finish: \(error.localizedDescription)\nCheck \(path) and branch \(branch) before retrying; any created worktree is kept.")
        }
    }

    /// Lightweight TOCTOU re-check immediately before `git worktree add` without
    /// re-running `rev-parse --show-toplevel` or `worktree list`.
    private func reverifyBeforeCheckout(
        directory: String,
        repositoryRoot: String,
        request: ForkAgentSession.Worktree,
        includeStatus: Bool
    ) async throws {
        async let headTask = gitCancellable(directory, ["rev-parse", "--verify", "HEAD"])
        async let dirtyTask: String = (!includeStatus || request.allowUncommittedChanges)
            ? ""
            : try await gitCancellable(repositoryRoot, ["status", "--porcelain", "--untracked-files=normal"])
        let head = try await headTask
        let dirty = try await dirtyTask
        guard head == request.expectedHead else {
            throw AgentForkError("Source HEAD changed. Refresh the worktree preview or reopen the form to review the new base commit.")
        }
        guard dirty.isEmpty || request.allowUncommittedChanges else {
            throw AgentForkError("The source has uncommitted or untracked files. Confirm that they will not be copied into the new worktree.")
        }
    }

    private func ignoreWorktrees(in root: String, name: String) async throws {
        if try await isWorktreeIgnored(in: root, name: name) {
            return
        }
        let excludePath = try await gitCancellable(root, ["rev-parse", "--path-format=absolute", "--git-path", "info/exclude"])
        let url = URL(fileURLWithPath: excludePath)
        let files = FileManager.default
        var contents = files.fileExists(atPath: excludePath) ? try String(contentsOf: url, encoding: .utf8) : ""
        if !contents.hasSuffix("\n"), !contents.isEmpty {
            contents += "\n"
        }
        if !contents.components(separatedBy: "\n").contains("/.worktrees/") {
            contents += "/.worktrees/\n"
        }
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        guard try await isWorktreeIgnored(in: root, name: name) else {
            throw AgentForkError("Git ignore rules override info/exclude for .worktrees/\(name). Add /.worktrees/ after conflicting rules in the repository's .gitignore before retrying. No worktree was created.")
        }
    }

    private func isWorktreeIgnored(in root: String, name: String) async throws -> Bool {
        let result = try await runGitCancellable(root, ["check-ignore", "--quiet", "--no-index", ".worktrees/\(name)/"])
        guard result.exitCode == 0 || result.exitCode == 1 else { throw AgentForkError(result.stderrString) }
        return result.isSuccess
    }

    private func runGitCancellable(_ directory: String, _ arguments: [String], timeout: TimeInterval = 15) async throws -> ProcessResult {
        // Pass `--no-optional-locks` on every cancellable read-only Git probe so
        // `SIGKILL` on cancellation can never leave `.git/index.lock` behind (R06).
        try await processes.runCancellable(
            "/usr/bin/git",
            ["--no-optional-locks", "-C", directory] + arguments,
            nil,
            timeout
        )
    }

    private func gitCancellable(_ directory: String, _ arguments: [String], timeout: TimeInterval = 15) async throws -> String {
        let result = try await runGitCancellable(directory, arguments, timeout: timeout)
        guard result.isSuccess else {
            throw ProcessRunnerError.executionFailed(exitCode: result.exitCode, stderr: result.stderrString)
        }
        return result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func git(_ directory: String, _ arguments: [String], timeout: TimeInterval = 15) async throws -> String {
        let result = try await processes.runOrThrow(executable: "/usr/bin/git", arguments: ["-C", directory] + arguments, timeout: timeout)
        return result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

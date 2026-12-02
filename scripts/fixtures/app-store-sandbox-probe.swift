import Foundation

struct ProbeResult: Codable {
    let label: String
    let succeeded: Bool
    let detail: String
}

func run(_ label: String, executable: String, arguments: [String], home: URL) -> ProbeResult {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = ["HOME": home.path, "TMPDIR": home.appendingPathComponent("tmp").path,
                           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "en_US.UTF-8"]
    process.standardOutput = output
    process.standardError = output
    do {
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ProbeResult(label: label, succeeded: process.terminationStatus == 0,
                           detail: String(decoding: data.prefix(4096), as: UTF8.self))
    } catch {
        return ProbeResult(label: label, succeeded: false, detail: error.localizedDescription)
    }
}

let args = CommandLine.arguments
let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
let directory = home.appendingPathComponent("Library/Caches/CtrlXStoreProbe/" + (Bundle.main.bundleIdentifier ?? UUID().uuidString), isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
let workingHome = directory.appendingPathComponent("home", isDirectory: true)
try FileManager.default.createDirectory(at: workingHome.appendingPathComponent("tmp"), withIntermediateDirectories: true)
var results: [ProbeResult] = []
do {
    _ = try Data(contentsOf: URL(fileURLWithPath: args[1]))
    results.append(.init(label: "read-ungranted-fixture", succeeded: true, detail: "Read outside the container"))
} catch {
    results.append(.init(label: "read-ungranted-fixture", succeeded: false, detail: error.localizedDescription))
}

results.append(run("system-tool", executable: "/usr/bin/true", arguments: [], home: workingHome))
results.append(run("external-tmux-version", executable: args[2], arguments: ["-V"], home: workingHome))
let socket = FileManager.default.temporaryDirectory.appendingPathComponent("cxs-" + String(UUID().uuidString.prefix(8)) + ".sock").path
let created = run("private-tmux-session", executable: args[2],
                  arguments: ["-S", socket, "-f", "/dev/null", "new-session", "-d", "-s", "ctrlx-store-probe", "/bin/cat"], home: workingHome)
results.append(created)
if created.succeeded {
    results.append(run("private-tmux-cleanup", executable: args[2], arguments: ["-S", socket, "kill-server"], home: workingHome))
}

try JSONEncoder().encode(results).write(to: directory.appendingPathComponent("result.json"), options: .atomic)

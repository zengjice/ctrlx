import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCore
import CtrlxNetworking
import Dependencies
import Foundation

package actor HostUtilityCLIService {
    package nonisolated static let methods = ["cache.info", "cache.clean", "relay.speedTest"]
    @Dependency(FileBrowserDownloadClient.self) private var downloads
    @Dependency(NetworkCacheClient.self) private var network
    @Dependency(RelaySpeedTestClient.self) private var speedTest
    private var measuring = false

    package func handle(_ request: JSONRPCRequest, server: String, hostIDs: [String]) async -> JSONRPCResponse {
        do {
            switch request.method {
            case "cache.info",
                 "cache.clean":
                guard Set(request.params.keys).isSubset(of: request.method == "cache.clean" ? ["kind"] : []) else { throw RoomNotesWire.Failure("Unsupported cache parameters.") }
                let kind = request.params["kind"]?.stringValue ?? "files"
                guard ["files", "network", "all"].contains(kind), request.params["kind"] == nil || request.params["kind"]?.stringValue != nil else { throw RoomNotesWire.Failure("Choose files, network or all.") }
                let clean = request.method == "cache.clean"
                var result: [String: JSONValue] = [:]
                if !clean || kind != "network" {
                    let files = try await (clean ? downloads.cleanCache() : downloads.cacheInfo())
                    result["files"] = .object(["path": .string(files.directory.path), "exists": .bool(files.exists), "disk_bytes": .int(Int(files.sizeBytes)), "reclaimable_bytes": .int(Int(files.reclaimableBytes)), "maximum_bytes": .int(Int(files.maximumBytes))])
                }
                if !clean || kind != "files" {
                    let responses = await (clean ? network.clear() : network.info())
                    result["network"] = .object(["disk_bytes": .int(Int(responses.diskBytes)), "memory_bytes": .int(Int(responses.memoryBytes)), "disk_capacity": .int(Int(responses.diskCapacity)), "memory_capacity": .int(Int(responses.memoryCapacity))])
                }
                return .init(id: request.id, result: result)
            case "relay.speedTest":
                guard Set(request.params.keys).isSubset(of: ["server"]), request.params["server"] == nil || request.params["server"]?.stringValue != nil else { throw RoomNotesWire.Failure("Expected an optional server URL.") }
                guard !measuring else { throw RoomNotesWire.Failure("A CLI Relay speed test is already running. Wait for it to finish.") }
                measuring = true
                defer { measuring = false }
                let result = try await speedTest.run(request.params["server"]?.stringValue ?? server, hostIDs) { _ in }
                return .init(id: request.id, result: ["connection_ms": .double(result.connectionMilliseconds), "latency_ms": .double(result.averageLatency), "latency_samples_ms": .array(result.latencyMilliseconds.map(JSONValue.double)), "jitter_ms": .double(result.jitterMilliseconds), "upload_mbps": .double(result.uploadMbps), "download_mbps": .double(result.downloadMbps), "measured_at": .string(ISO8601DateFormatter().string(from: result.measuredAt))])
            default: return .methodNotFound(id: request.id, request.method)
            }
        } catch {
            return .init(id: request.id, error: .init(code: "operation_failed", message: error.localizedDescription))
        }
    }
}

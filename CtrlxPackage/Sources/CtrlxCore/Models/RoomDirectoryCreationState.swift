import CtrlxNetworking
import Foundation

package struct RoomDirectoryCreationState {
    package struct Request: Identifiable {
        package let id = UUID()
        package let hostID: String
        package let path: String
        package let command: CreateRoomDirectory
    }

    package private(set) var request: Request?
    package private(set) var error: String?
    package var isCreating: Bool { request != nil }

    package init() { }

    package mutating func begin(hostID: String, path: String, parentDirectory: String, name: String) -> Request? {
        guard request == nil, RoomDirectoryName.isValid(name) else { return nil }
        let request = Request(hostID: hostID, path: path, command: .init(parentDirectory: parentDirectory, name: name))
        self.request = request
        error = nil
        return request
    }

    // The filesystem mutation may finish after leaving the form. It must not
    // navigate a new Host/path or turn into a session launch.
    package mutating func finish(_ id: UUID, directory: String, hostID: String, path: String) -> String? {
        guard let request, request.id == id else { return nil }
        self.request = nil
        return request.hostID == hostID && request.path == path ? directory : nil
    }

    package mutating func fail(_ id: UUID, message: String, hostID: String, path: String) {
        guard let request, request.id == id else { return }
        self.request = nil
        if request.hostID == hostID && request.path == path { error = message }
    }

    package mutating func cancel() { request = nil }
}

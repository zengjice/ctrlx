/// Session names are unique only within one Host.
enum SidebarRoomSelection: Hashable {
    case local(sessionName: String)
    case remote(hostID: String, sessionName: String)
}

import SwiftUI

private struct TerminalFileLinkActionKey: EnvironmentKey {
    static let defaultValue: (@MainActor (TerminalFileLinkRequest) -> Void)? = nil
}

public extension EnvironmentValues {
    var openTerminalFileLink: (@MainActor (TerminalFileLinkRequest) -> Void)? {
        get { self[TerminalFileLinkActionKey.self] }
        set { self[TerminalFileLinkActionKey.self] = newValue }
    }
}

public extension View {
    @MainActor
    func terminalFileLinkTask(
        _ request: Binding<TerminalFileLinkRequest?>,
        perform: @escaping @MainActor (TerminalFileLinkRequest) async -> Void
    ) -> some View {
        task(id: request.wrappedValue) {
            guard let value = request.wrappedValue else { return }
            await perform(value)
            if request.wrappedValue == value {
                request.wrappedValue = nil
            }
        }
    }
}

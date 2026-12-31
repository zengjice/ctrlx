/// Serial terminal ownership and snapshot boundaries, independent of AppKit rendering.
@globalActor
public actor TerminalIOActor {
    public static let shared = TerminalIOActor()
}

extension TerminalIOActor {
    package static func run<T: Sendable>(_ operation: @TerminalIOActor @Sendable () throws -> T) async rethrows -> T {
        try await operation()
    }
}

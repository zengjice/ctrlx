import CtrlxNetworking
import Foundation

/// A native question can remain open while the Agent works. Its plugin owns
/// navigation; the Host supplies serialized, identity-checked terminal access.
public protocol PluginQuestionAnswering: PluginCore {
    func chatQuestions(requestIDs: [String]) async -> [AgentChatForm]
    func answerQuestion(sessionID: String, requestID: String, answers: [QuestionAnswer], activeRequestIDs: Set<String>?, terminal: PluginQuestionTerminal) async throws
}

public struct PluginQuestionTerminal: Sendable {
    public struct Screen: Sendable, Equatable {
        public let lines: [String]
        public let cursorX: Int
        public let cursorY: Int
        public let inputSurface: Range<Int>?
        public let dimmedInput: Bool
        public let cursorVisible: Bool

        public init(lines: [String], cursorX: Int, cursorY: Int, inputSurface: Range<Int>? = nil, dimmedInput: Bool = false, cursorVisible: Bool = true) {
            self.lines = lines
            self.cursorX = cursorX
            self.cursorY = cursorY
            self.inputSurface = inputSurface
            self.dimmedInput = dimmedInput
            self.cursorVisible = cursorVisible
        }

        public func matchesInput(_ other: Self) -> Bool {
            guard cursorX == other.cursorX, cursorY == other.cursorY, cursorVisible == other.cursorVisible, inputSurface == other.inputSurface, dimmedInput == other.dimmedInput else { return false }
            if let surface = inputSurface {
                guard surface.lowerBound >= 0, surface.upperBound <= min(lines.count, other.lines.count) else { return false }
                return lines[surface].elementsEqual(other.lines[surface])
            }
            return lines == other.lines
        }
    }

    public enum Input: Sendable, Equatable {
        case key(String)
        case paste(String)
    }

    public let capture: @Sendable () async throws -> Screen
    public let send: @Sendable (Input, Screen) async throws -> Void

    public init(capture: @escaping @Sendable () async throws -> Screen, send: @escaping @Sendable (Input, Screen) async throws -> Void) {
        self.capture = capture
        self.send = send
    }
}

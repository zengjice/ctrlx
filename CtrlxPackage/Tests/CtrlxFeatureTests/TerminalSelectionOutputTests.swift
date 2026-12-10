import Foundation
import Testing
@testable import CtrlxFeature

@Suite("Terminal selection output")
struct TerminalSelectionOutputTests {
    @Test("Deferred output retains split UTF-8 and escape sequences in wire order")
    func orderedChunks() {
        var output = TerminalSelectionOutput()
        let bytes = Array("\u{1b}[2;3r你好\r\n\u{1b}[?1049h".utf8)
        for byte in bytes {
            let retained = output.append([byte][...])
            #expect(retained)
        }
        #expect(output.take() == Data(bytes))
        #expect(output.take().isEmpty)
        let retainedNext = output.append(Array("next".utf8)[...])
        #expect(retainedNext)
        #expect(output.take() == Data("next".utf8))
    }

    @Test("Reaching the bound preserves retained bytes and rejects the whole next chunk")
    func boundedOutput() {
        var output = TerminalSelectionOutput()
        let bytes = [UInt8](repeating: 65, count: TerminalSelectionOutput.maximumBytes)
        let retained = output.append(bytes[...])
        #expect(retained)
        let empty = output.append([])
        #expect(empty)
        let overflow = output.append([66, 67][...])
        #expect(!overflow)
        #expect(output.take() == Data(bytes))
        let afterDrain = output.append([66, 67][...])
        #expect(afterDrain)
        #expect(output.take() == Data([66, 67]))
    }
}

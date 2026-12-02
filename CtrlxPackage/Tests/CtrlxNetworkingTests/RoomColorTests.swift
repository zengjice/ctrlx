import Foundation
import Testing
@testable import CtrlxNetworking

@Suite("RoomColor parsing")
struct RoomColorTests {
    @Test("Each canonical name parses to its case")
    func parsesCanonicalNames() {
        for color in RoomColor.allCases {
            #expect(RoomColor.parse(color.rawValue) == color)
        }
    }

    @Test("Parsing is case-insensitive")
    func parsingIsCaseInsensitive() {
        #expect(RoomColor.parse("Red") == .red)
        #expect(RoomColor.parse("BLUE") == .blue)
        #expect(RoomColor.parse("Yellow") == .yellow)
    }

    @Test("Aliases map to expected colors")
    func aliasesParse() {
        #expect(RoomColor.parse("violet") == .purple)
        #expect(RoomColor.parse("magenta") == .pink)
        #expect(RoomColor.parse("grey") == .gray)
    }

    @Test("Unknown values return nil")
    func unknownReturnsNil() {
        #expect(RoomColor.parse("chartreuse") == nil)
        #expect(RoomColor.parse("") == nil)
        #expect(RoomColor.parse("not-a-color") == nil)
    }

    @Test("Display name capitalises the first character")
    func displayNameIsCapitalised() {
        #expect(RoomColor.red.displayName == "Red")
        #expect(RoomColor.gray.displayName == "Gray")
    }

    @Test("Roundtrips through Codable")
    func roundtripsThroughCodable() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for color in RoomColor.allCases {
            let data = try encoder.encode(color)
            let decoded = try decoder.decode(RoomColor.self, from: data)
            #expect(decoded == color)
        }
    }
}

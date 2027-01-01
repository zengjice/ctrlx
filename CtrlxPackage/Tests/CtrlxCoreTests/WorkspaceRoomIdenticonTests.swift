import CtrlxCore
import CtrlxNetworking
import Foundation
import Testing

@Suite("WorkspaceRoom 5x5 pixel identicon")
struct WorkspaceRoomIdenticonTests {
    @Test("Identicon generation is deterministic across repeated calls for fixed UUIDs")
    func deterministicForFixedUUIDs() throws {
        let fixedStrings = [
            "00000000-0000-0000-0000-000000000000",
            "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF",
            "11111111-2222-3333-4444-555555555551",
            "12345678-9ABC-DEF0-1234-56789ABCDEF0",
        ]

        var generated: [WorkspaceRoomIdenticon] = []
        for raw in fixedStrings {
            let id = try #require(UUID(uuidString: raw))
            let first = WorkspaceRoomIdenticon(roomID: id)
            let second = WorkspaceRoomIdenticon(roomID: id)
            #expect(first == second)
            #expect(first.rows.count == WorkspaceRoomIdenticon.gridSize)
            #expect(first.rows.allSatisfy { $0.count == WorkspaceRoomIdenticon.gridSize })
            #expect((0..<WorkspaceRoomIdenticon.paletteCount).contains(first.paletteIndex))
            generated.append(first)
        }

        // Fixed UUIDs produce distinct patterns rather than collapsing to one fallback.
        #expect(Set(generated.map(\.rows)).count == fixedStrings.count)

        // Golden masks and palette indices verified independently against FNV-1a + SplitMix64 on UUID's 16 bytes
        // so cross-process determinism is strictly asserted (never Swift's per-process Hasher).
        let goldenVectors: [(String, UInt32, Int)] = [
            ("00000000-0000-0000-0000-000000000000", 0x045_7EA0, 11),
            ("FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF", 0x0A5_55D5, 9),
            ("11111111-2222-3333-4444-555555555551", 0x00F_C76A, 8),
            ("12345678-9ABC-DEF0-1234-56789ABCDEF0", 0x15A_A81F, 11),
        ]
        for (raw, expectedMask, expectedPalette) in goldenVectors {
            let uuid = try #require(UUID(uuidString: raw))
            let icon = WorkspaceRoomIdenticon(roomID: uuid)
            #expect(Self.bitmask(for: icon.rows) == expectedMask)
            #expect(icon.paletteIndex == expectedPalette)
        }
    }

    @Test("All generated identicons satisfy horizontal symmetry and density bounds [5, 24]")
    func symmetryAndDensityBounds() throws {
        var samples: [UUID] = [
            try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000000")),
            try #require(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")),
        ]
        for index in 0..<1_200 {
            let hi = UInt8((index >> 8) & 0xFF)
            let lo = UInt8(index & 0xFF)
            let alt = UInt8((index &* 37) & 0xFF)
            samples.append(UUID(uuid: (
                hi, lo, alt, hi ^ lo,
                0x42, 0x19, lo, hi,
                0x80 | (alt & 0x3F), lo ^ 0x5A, hi ^ 0xA5, alt,
                lo, hi, UInt8((index &* 13) & 0xFF), UInt8((index &* 7) & 0xFF)
            )))
        }

        var observedPalettes: Set<Int> = []
        var uniquePatterns: Set<UInt32> = []

        for uuid in samples {
            let identicon = WorkspaceRoomIdenticon(roomID: uuid)
            #expect(identicon.rows.count == 5)
            for row in identicon.rows {
                #expect(row.count == 5)
                #expect(row[0] == row[4])
                #expect(row[1] == row[3])
            }
            #expect(identicon.filledCount >= WorkspaceRoomIdenticon.minimumFilledCells)
            #expect(identicon.filledCount <= WorkspaceRoomIdenticon.maximumFilledCells)
            #expect((0..<WorkspaceRoomIdenticon.paletteCount).contains(identicon.paletteIndex))
            observedPalettes.insert(identicon.paletteIndex)
            uniquePatterns.insert(Self.bitmask(for: identicon.rows))
        }

        // All 12 fallback palettes are covered and pattern entropy is high.
        #expect(observedPalettes.count == WorkspaceRoomIdenticon.paletteCount)
        #expect(uniquePatterns.count > 1_000)
    }

    @Test("Explicit RoomColor overrides fallback palette across all 8 RoomColor cases")
    func roomColorMapping() throws {
        let roomID = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555551"))
        let identicon = WorkspaceRoomIdenticon(roomID: roomID)

        #expect(identicon.colorSource(roomColor: nil) == .palette(identicon.paletteIndex))
        for color in RoomColor.allCases {
            #expect(identicon.colorSource(roomColor: color) == .roomColor(color))
        }
    }

    private static func bitmask(for rows: [[Bool]]) -> UInt32 {
        var mask: UInt32 = 0
        for (r, row) in rows.enumerated() {
            for (c, filled) in row.enumerated() where filled {
                mask |= UInt32(1) << UInt32(r * 5 + c)
            }
        }
        return mask
    }
}

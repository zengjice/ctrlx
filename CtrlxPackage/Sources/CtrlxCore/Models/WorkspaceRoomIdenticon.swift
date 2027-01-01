import CtrlxNetworking
import Foundation

/// Deterministic 5×5 horizontally symmetric pixel identicon derived from a
/// `WorkspaceRoom`'s UUID. Uses a fixed FNV-1a + SplitMix64 mixing pipeline on
/// the UUID's 16 bytes so the pattern and palette are identical across launches,
/// devices, and platforms (never Swift's per-process `Hasher`).
public struct WorkspaceRoomIdenticon: Equatable, Hashable, Sendable {
    public enum ColorSource: Equatable, Hashable, Sendable {
        case palette(Int)
        case roomColor(RoomColor)
    }

    public static let gridSize = 5
    public static let halfColumns = 3
    public static let paletteCount = 12
    public static let minimumFilledCells = 5
    public static let maximumFilledCells = 24

    /// 5×5 grid of filled cells, guaranteed horizontally symmetric
    /// (`rows[r][c] == rows[r][4 - c]`) with `5 <= filledCount <= 24`.
    public let rows: [[Bool]]

    /// Deterministic fallback palette index in `0 ..< paletteCount`, used when
    /// the room has no explicit `RoomColor`.
    public let paletteIndex: Int

    public var filledCount: Int {
        rows.reduce(0) { sum, row in
            sum + row.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
    }

    public init(roomID: UUID) {
        let bytes = Self.uuidBytes(roomID)
        let patternHash = Self.mix64(Self.fnv1a64(bytes, domain: 0x00))
        let paletteHash = Self.mix64(Self.fnv1a64(bytes, domain: 0xA5))

        var grid = Array(repeating: Array(repeating: false, count: Self.gridSize), count: Self.gridSize)
        var count = 0
        for row in 0..<Self.gridSize {
            for col in 0..<Self.halfColumns {
                let bitIndex = row * Self.halfColumns + col
                let isFilled = ((patternHash >> UInt64(bitIndex)) & 1) == 1
                if isFilled {
                    let mirror = Self.gridSize - 1 - col
                    grid[row][col] = true
                    grid[row][mirror] = true
                    count += (col == mirror) ? 1 : 2
                }
            }
        }

        // Enforce density bounds [5, 24] while preserving horizontal symmetry.
        if count < Self.minimumFilledCells {
            // Deterministic fallback coordinates prioritizing a balanced center silhouette.
            let fillCandidates: [(Int, Int)] = [
                (1, 1), (2, 2), (3, 1), (1, 2), (2, 0), (3, 2), (0, 1), (4, 1),
            ]
            let startOffset = Int((patternHash >> 15) % UInt64(fillCandidates.count))
            for step in 0..<fillCandidates.count where count < Self.minimumFilledCells {
                let (row, col) = fillCandidates[(startOffset + step) % fillCandidates.count]
                guard !grid[row][col] else { continue }
                let mirror = Self.gridSize - 1 - col
                grid[row][col] = true
                grid[row][mirror] = true
                count += (col == mirror) ? 1 : 2
            }
        } else if count > Self.maximumFilledCells {
            let clearCandidates: [(Int, Int)] = [
                (0, 0), (4, 0), (0, 2), (4, 2), (2, 0),
            ]
            let pick = clearCandidates[Int((patternHash >> 18) % UInt64(clearCandidates.count))]
            let mirror = Self.gridSize - 1 - pick.1
            grid[pick.0][pick.1] = false
            grid[pick.0][mirror] = false
        }

        self.rows = grid
        self.paletteIndex = Int(paletteHash % UInt64(Self.paletteCount))
    }

    public func colorSource(roomColor: RoomColor?) -> ColorSource {
        if let roomColor {
            return .roomColor(roomColor)
        }
        return .palette(paletteIndex)
    }

    private static func uuidBytes(_ id: UUID) -> [UInt8] {
        let u = id.uuid
        return [
            u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7,
            u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15,
        ]
    }

    private static func fnv1a64(_ bytes: [UInt8], domain: UInt8) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01B3
        hash ^= UInt64(domain)
        hash &*= prime
        for byte in bytes {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        return hash
    }

    private static func mix64(_ value: UInt64) -> UInt64 {
        var x = value
        x ^= x >> 30
        x &*= 0xBF58_476D_1CE4_E5B9
        x ^= x >> 27
        x &*= 0x94D0_49BB_1331_11EB
        x ^= x >> 31
        return x
    }
}

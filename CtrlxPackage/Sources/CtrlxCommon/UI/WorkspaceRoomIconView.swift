import CtrlxCore
import CtrlxNetworking
import SwiftUI

/// Renders a unified `WorkspaceRoom`'s icon:
/// - When a non-empty custom `emoji` is set, displays `RoomEmojiBadge` so user
///   choice always takes precedence.
/// - Otherwise displays a deterministic 5×5 symmetric pixel identicon derived
///   from `roomID`, tinted by `color` when set or one of 12 adaptive palettes.
public struct WorkspaceRoomIconView: View {
    public let roomID: UUID
    public let emoji: String?
    public let color: RoomColor?
    public let size: CGFloat
    public let emojiFont: Font

    @Environment(\.colorScheme) private var colorScheme

    public init(
        roomID: UUID,
        emoji: String? = nil,
        color: RoomColor? = nil,
        size: CGFloat = 20,
        emojiFont: Font? = nil
    ) {
        self.roomID = roomID
        self.emoji = emoji
        self.color = color
        self.size = size
        self.emojiFont = emojiFont ?? .system(size: max(12, size * 0.78))
    }

    private var normalizedEmoji: String? {
        guard let trimmed = emoji?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public var body: some View {
        if let normalizedEmoji {
            RoomEmojiBadge(emoji: normalizedEmoji)
                .font(emojiFont)
        } else {
            identiconView
        }
    }

    private var identiconView: some View {
        let identicon = WorkspaceRoomIdenticon(roomID: roomID)
        let style = Self.style(for: identicon.colorSource(roomColor: color), colorScheme: colorScheme)
        let cornerRadius = max(3, size * 0.23)

        return Canvas { context, canvasSize in
            let side = min(canvasSize.width, canvasSize.height)
            let originX = (canvasSize.width - side) / 2
            let originY = (canvasSize.height - side) / 2
            let padding = max(2, side * 0.145)
            let gridSpan = max(1, side - padding * 2)
            let step = gridSpan / CGFloat(WorkspaceRoomIdenticon.gridSize)
            let gap = side >= 24 ? 0.75 : 0.35
            let cellSide = max(1, step - gap)
            let cellCorner = max(0.4, cellSide * 0.18)

            for row in 0..<WorkspaceRoomIdenticon.gridSize {
                for col in 0..<WorkspaceRoomIdenticon.gridSize where identicon.rows[row][col] {
                    let rect = CGRect(
                        x: originX + padding + CGFloat(col) * step + gap / 2,
                        y: originY + padding + CGFloat(row) * step + gap / 2,
                        width: cellSide,
                        height: cellSide
                    )
                    context.fill(
                        Path(roundedRect: rect, cornerRadius: cellCorner),
                        with: .color(style.foreground)
                    )
                }
            }
        }
        .frame(width: size, height: size)
        .background(style.background, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(style.border, lineWidth: 0.75)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("workspace-room-identicon-\(roomID.uuidString)")
        .accessibilityLabel("Room icon")
        .accessibilityValue(color?.rawValue ?? "palette-\(identicon.paletteIndex)")
    }

    private struct IdenticonPaletteStyle {
        let foreground: Color
        let background: Color
        let border: Color
    }

    private struct PaletteRGB {
        let light: (Double, Double, Double)
        let dark: (Double, Double, Double)
    }

    private static let defaultPalettes: [PaletteRGB] = [
        .init(light: (0.29, 0.34, 0.85), dark: (0.55, 0.62, 0.99)), // Indigo
        .init(light: (0.06, 0.56, 0.52), dark: (0.27, 0.82, 0.76)), // Teal
        .init(light: (0.86, 0.34, 0.25), dark: (0.98, 0.54, 0.45)), // Coral
        .init(light: (0.76, 0.47, 0.05), dark: (0.96, 0.72, 0.26)), // Amber
        .init(light: (0.12, 0.58, 0.34), dark: (0.35, 0.83, 0.57)), // Emerald
        .init(light: (0.82, 0.24, 0.48), dark: (0.97, 0.50, 0.68)), // Rose
        .init(light: (0.14, 0.46, 0.86), dark: (0.43, 0.70, 0.99)), // Cobalt
        .init(light: (0.53, 0.28, 0.84), dark: (0.73, 0.54, 0.98)), // Violet
        .init(light: (0.05, 0.52, 0.74), dark: (0.32, 0.78, 0.95)), // Cyan
        .init(light: (0.74, 0.36, 0.18), dark: (0.93, 0.57, 0.38)), // Terracotta
        .init(light: (0.42, 0.55, 0.14), dark: (0.68, 0.82, 0.34)), // Olive
        .init(light: (0.64, 0.24, 0.66), dark: (0.86, 0.50, 0.88)), // Plum
    ]

    private static func paletteRGB(for roomColor: RoomColor) -> PaletteRGB {
        switch roomColor {
        case .red: .init(light: (0.84, 0.22, 0.22), dark: (0.99, 0.45, 0.43))
        case .orange: .init(light: (0.84, 0.44, 0.10), dark: (0.99, 0.66, 0.30))
        case .yellow: .init(light: (0.74, 0.55, 0.04), dark: (0.98, 0.82, 0.28))
        case .green: .init(light: (0.13, 0.58, 0.30), dark: (0.36, 0.84, 0.52))
        case .blue: .init(light: (0.14, 0.47, 0.88), dark: (0.42, 0.71, 0.99))
        case .purple: .init(light: (0.55, 0.29, 0.84), dark: (0.75, 0.55, 0.99))
        case .pink: .init(light: (0.85, 0.24, 0.52), dark: (0.99, 0.50, 0.72))
        case .gray: .init(light: (0.38, 0.41, 0.46), dark: (0.68, 0.72, 0.77))
        }
    }

    private static func style(
        for source: WorkspaceRoomIdenticon.ColorSource,
        colorScheme: ColorScheme
    ) -> IdenticonPaletteStyle {
        let rgb: PaletteRGB = switch source {
        case let .palette(index):
            defaultPalettes[index % defaultPalettes.count]
        case let .roomColor(roomColor):
            paletteRGB(for: roomColor)
        }
        let c = colorScheme == .dark ? rgb.dark : rgb.light
        let foreground = Color(red: c.0, green: c.1, blue: c.2)
        let background = colorScheme == .dark
            ? foreground.opacity(0.18)
            : foreground.opacity(0.13)
        let border = colorScheme == .dark
            ? foreground.opacity(0.28)
            : foreground.opacity(0.18)
        return IdenticonPaletteStyle(foreground: foreground, background: background, border: border)
    }
}

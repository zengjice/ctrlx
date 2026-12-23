import SwiftUI

public enum OrbieChatStyle {
    public static let accent = Color(red: 0.67, green: 0.43, blue: 0.32)
}

public struct OrbieChatIdentity: View {
    let title: String
    let subtitle: String?
    let isOrbiter: Bool
    let icon: String?
    let compact: Bool

    public init(title: String, subtitle: String? = nil, isOrbiter: Bool = false, icon: String? = nil, compact: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.isOrbiter = isOrbiter
        self.icon = icon
        self.compact = compact
    }

    /// Splits a leading Bot icon prefix (e.g. `"📖 Vocabulary"`) so the icon renders
    /// cleanly inside the avatar circle without duplicating next to a branch symbol.
    public static func splitTitle(_ title: String, explicitIcon: String? = nil) -> (icon: String?, displayTitle: String) {
        if let explicitIcon, !explicitIcon.isEmpty {
            let prefix = explicitIcon + " "
            if title.hasPrefix(prefix), title.count > prefix.count {
                return (explicitIcon, String(title.dropFirst(prefix.count)))
            }
            return (explicitIcon, title)
        }
        guard
            let first = title.first,
            let spaceIndex = title.index(title.startIndex, offsetBy: 1, limitedBy: title.endIndex),
            spaceIndex < title.endIndex,
            title[spaceIndex] == " ",
            first.unicodeScalars.contains(where: { !$0.isASCII }) else {
            return (nil, title)
        }
        let rest = String(title[title.index(after: spaceIndex)...]).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return (nil, title) }
        return (String(first), rest)
    }

    public var body: some View {
        let resolved = isOrbiter ? Self.splitTitle(title, explicitIcon: icon) : (icon: nil as String?, displayTitle: title)
        let avatarSize: CGFloat = compact ? 26 : 34
        HStack(spacing: compact ? 8 : 10) {
            Group {
                if let glyph = resolved.icon {
                    Text(glyph)
                        .font(.system(size: compact ? 13 : 16))
                } else {
                    (isOrbiter ? Symbols.arrowTriangleBranch : Symbols.sparkles).image
                        .font(.system(size: compact ? 13 : 16, weight: .medium))
                        .foregroundStyle(OrbieChatStyle.accent)
                }
            }
            .frame(width: avatarSize, height: avatarSize)
            .background(OrbieChatStyle.accent.opacity(0.13), in: Circle())
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: compact ? 1 : 2) {
                Text(resolved.displayTitle).font(compact ? .subheadline.weight(.semibold) : .headline).lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}

public struct OrbieSendButton: View {
    package static let minimumHitSize: CGFloat = 44

    let enabled: Bool
    let compact: Bool
    let send: () -> Void

    public init(enabled: Bool, compact: Bool = false, send: @escaping () -> Void) {
        self.enabled = enabled
        self.compact = compact
        self.send = send
    }

    public var body: some View {
        Button(action: send) {
            Symbols.arrowUp.image.font(.system(size: compact ? 14 : 18, weight: .semibold))
                .foregroundStyle(enabled ? Color.white : Color.secondary)
                .frame(width: compact ? 24 : 40, height: compact ? 24 : 40)
                .background(enabled ? OrbieChatStyle.accent : Color.secondary.opacity(0.1), in: Circle())
                .frame(minWidth: Self.minimumHitSize, minHeight: Self.minimumHitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel("Send message")
    }
}

public extension View {
    func orbieComposerSurface() -> some View {
        padding(10)
            .background(.background, in: RoundedRectangle(cornerRadius: 24))
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(.primary.opacity(0.12)))
    }
}

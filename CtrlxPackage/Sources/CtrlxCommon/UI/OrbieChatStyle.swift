import SwiftUI

public enum OrbieChatStyle {
    /// Unified WCAG-verified warm copper foreground accent shared with `CtrlxColors`.
    public static var accent: Color {
        CtrlxColors.brandCopper
    }

    /// Filled button copper guaranteed >= 4.5:1 against white icons in both appearances.
    public static var accentFill: Color {
        CtrlxColors.brandCopperFill
    }
}

public struct OrbieChatIdentity: View {
    let title: String
    let subtitle: String?
    let isOrbiter: Bool
    let icon: String?
    let compact: Bool

    @ScaledMetric(relativeTo: .body) private var regularAvatarSize: CGFloat = 34
    @ScaledMetric(relativeTo: .subheadline) private var compactAvatarSize: CGFloat = 26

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
        let avatarSize = min(compact ? compactAvatarSize : regularAvatarSize, compact ? 36 : 48)
        HStack(spacing: compact ? 8 : 10) {
            Group {
                if let glyph = resolved.icon {
                    Text(glyph)
                        .font(compact ? .footnote : .callout)
                } else {
                    (isOrbiter ? Symbols.arrowTriangleBranch : Symbols.sparkles).image
                        .font(compact ? .footnote.weight(.medium) : .callout.weight(.medium))
                        .foregroundStyle(OrbieChatStyle.accent)
                }
            }
            .frame(width: avatarSize, height: avatarSize)
            .background(OrbieChatStyle.accent.opacity(0.14), in: Circle())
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
        let visualSize: CGFloat = compact ? 28 : 38
        #if os(iOS)
            let hitSize = Self.minimumHitSize
        #else
            let hitSize: CGFloat = compact ? 32 : Self.minimumHitSize
        #endif
        Button(action: send) {
            Symbols.arrowUp.image
                .font(compact ? .footnote.weight(.semibold) : .body.weight(.semibold))
                .foregroundStyle(enabled ? Color.white : Color.secondary)
                .frame(width: visualSize, height: visualSize)
                .background(enabled ? OrbieChatStyle.accentFill : Color.secondary.opacity(0.12), in: Circle())
                .frame(minWidth: hitSize, minHeight: hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.ctrlxPressable(pressedScale: 0.92))
        .disabled(!enabled)
        .accessibilityLabel("Send message")
    }
}

public extension View {
    func orbieComposerSurface(cornerRadius: CGFloat = CtrlxCornerRadius.lg) -> some View {
        modifier(OrbieComposerSurfaceModifier(cornerRadius: cornerRadius))
    }
}

private struct OrbieComposerSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let borderWidth: CGFloat = contrast == .increased ? 1.5 : 0.75
        content
            .padding(10)
            .background {
                if reduceTransparency {
                    shape.fill(.background)
                } else {
                    shape.fill(.background.opacity(colorScheme == .dark ? 0.92 : 0.96))
                }
            }
            .overlay(
                shape.strokeBorder(
                    CtrlxColors.hairlineBorder(colorScheme: colorScheme, contrast: contrast),
                    lineWidth: borderWidth
                )
            )
    }
}

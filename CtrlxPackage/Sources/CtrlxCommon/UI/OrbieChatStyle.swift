import SwiftUI

public enum OrbieChatStyle {
    public static let accent = Color(red: 0.67, green: 0.43, blue: 0.32)
}

public struct OrbieChatIdentity: View {
    let title: String
    let subtitle: String?
    let isOrbiter: Bool

    public init(title: String, subtitle: String? = nil, isOrbiter: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.isOrbiter = isOrbiter
    }

    public var body: some View {
        HStack(spacing: 10) {
            (isOrbiter ? Symbols.arrowTriangleBranch : Symbols.sparkles).image
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(OrbieChatStyle.accent)
                .frame(width: 34, height: 34)
                .background(OrbieChatStyle.accent.opacity(0.13), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).lineLimit(1)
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
    let send: () -> Void

    public init(enabled: Bool, send: @escaping () -> Void) {
        self.enabled = enabled
        self.send = send
    }

    public var body: some View {
        Button(action: send) {
            Symbols.arrowUp.image.font(.system(size: 18, weight: .semibold))
                .foregroundStyle(enabled ? Color.white : Color.secondary)
                .frame(width: 40, height: 40)
                .background(enabled ? OrbieChatStyle.accent : Color.secondary.opacity(0.1), in: Circle())
                .frame(minWidth: Self.minimumHitSize, minHeight: Self.minimumHitSize)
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

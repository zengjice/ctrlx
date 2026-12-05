import Foundation

/// Deterministic previews of existing text; never generate a new outcome.
public enum NotificationCopy {
    public static func preview(_ text: String, maximumUTF8Bytes: Int = 600) -> String {
        let lines = text.components(separatedBy: .newlines).compactMap { line -> String? in
            var line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.hasPrefix("```"), !line.hasPrefix("~~~") else { return nil }
            if line.hasPrefix("#") {
                let remainder = line.drop(while: { $0 == "#" })
                if remainder.first?.isWhitespace == true {
                    line = String(remainder)
                }
            } else if ["- ", "* ", "> "].contains(where: { line.hasPrefix($0) }) {
                line = String(line.dropFirst(2))
            }
            return line.isEmpty ? nil : line
        }
        let plain = lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return NotificationContent.truncatedContext(plain, maximumUTF8Bytes: maximumUTF8Bytes)
    }

    public static func context(_ parts: [String?]) -> String? {
        let text = parts.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return text.isEmpty ? nil : NotificationContent.truncatedContext(text, maximumUTF8Bytes: NotificationContent.maximumContextSubtitleBytes)
    }
}

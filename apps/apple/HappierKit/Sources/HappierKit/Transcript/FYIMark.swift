import Foundation

/// `<fyi>` on the first line of an agent's message: it's only for the record (a child session's
/// report with nothing in it for the user), so it's shown dimmed and never read aloud by itself. The
/// base system prompt teaches it (`HAPPIER_BASE_SYSTEM_PROMPT_FYI_V1`).
public enum FYIMark {
    /// A message that offers replies asks something, so it's heard whatever its mark says.
    public static func isOn(_ text: String) -> Bool {
        text.prefixMatch(of: opening) != nil && !text.contains("<options>")
    }

    /// The message without the mark: what's shown and said.
    public static func removed(from text: String) -> String {
        guard let mark = text.prefixMatch(of: opening) else { return text }
        return String(text[mark.range.upperBound...].replacing(closing, with: ""))
    }

    nonisolated(unsafe) private static let opening = /\s*<fyi\s*\/?>\s*/.ignoresCase()
    nonisolated(unsafe) private static let closing = /\s*<\/fyi>\s*$/.ignoresCase()
}

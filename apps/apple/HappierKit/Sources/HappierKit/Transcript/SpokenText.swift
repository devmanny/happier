import Foundation
import NaturalLanguage

/// The text a "Speak" action reads aloud: what the bubble shows, without Markdown syntax. Code
/// blocks and reply options are skipped; table rows are read as "Header: value." pairs.
public enum SpokenText {
    /// To be shown, on the watch: its links are still there.
    public static func from(markdown: String) -> String {
        from(segments: MarkdownSegments.parse(markdown), clean: plain)
    }

    /// The same text to be read aloud, without its links' addresses or codes, in sentences: the steps
    /// "back" and "forward" move between. Every line is its own step too (a heading, a list item).
    public static func sentences(markdown: String) -> [String] {
        from(segments: MarkdownSegments.parse(markdown), clean: { sayable(plain($0)) }).split(separator: "\n").flatMap { line -> [String] in
            let line = String(line)
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = line
            return tokenizer.tokens(for: line.startIndex..<line.endIndex)
                .map { line[$0].trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
    }

    /// The same text in a few sentences at a time, the first ones by themselves so reading starts right
    /// away: for `SpeechStream`, where each piece costs a moment to begin.
    public static func pieces(markdown: String, characters: Int = 300) -> [String] {
        var pieces: [String] = []
        for sentence in sentences(markdown: markdown) {
            if pieces.count > 1, let last = pieces.last, last.count + sentence.count < characters {
                pieces[pieces.count - 1] = last + (last.last?.isPunctuation == true ? " " : ". ") + sentence
            } else {
                pieces.append(sentence)
            }
        }
        return pieces
    }

    private static func from(segments: [MarkdownSegments.Segment], clean: (String) -> String) -> String {
        var parts: [String] = []
        for segment in segments {
            switch segment {
            case .prose(let text):
                let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map { clean(String($0)) }
                parts.append(contentsOf: lines.filter { !$0.isEmpty })
            case .table(let table):
                for row in table.rows {
                    let pairs = zip(table.headers, row).compactMap { header, cell -> String? in
                        let value = clean(cell)
                        return value.isEmpty ? nil : "\(clean(header)): \(value)."
                    }
                    if !pairs.isEmpty { parts.append(pairs.joined(separator: " ")) }
                }
            case .quote(let inner):
                let text = from(segments: inner, clean: clean)
                if !text.isEmpty { parts.append(text) }
            case .code, .command, .options, .sessions:
                continue
            }
        }
        return parts.joined(separator: "\n")
    }

    /// One line of inline Markdown as plain text (headings, list markers, emphasis, code, links).
    private static func plain(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        if let range = text.range(of: #"^(#{1,6}|[-*+]|\d+[.)])\s+"#, options: .regularExpression) {
            text.removeSubrange(range)
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let attributed = try? AttributedString(markdown: text, options: options) {
            text = String(attributed.characters)
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// An address: with its scheme, from `www.`, or a domain with a path. A domain by itself is words, and
    /// so is `Node.js/Bun`: hence the list. The punctuation after it isn't its own.
    private static let link = #"(?<![\w@./-])(?i:[a-z][a-z0-9+.-]*://|www\.|(?:[a-z0-9-]+\.)+(?:com|org|net|io|dev|app|ai|cloud|mx|me|co|gov|edu|us|es|info|to|ly|be|gg|so)(?::\d+)?/)[^\s<>"“”«»]*[^\s<>"“”«».,;:!?…)\]]"#

    /// An id, a hash or a very long number: a UUID, letters and digits that take turns, a hexadecimal word
    /// with both, or eleven digits. `FALL140`, `1920x1080` and a phone number are words.
    private static let code = #"(?<![\p{L}\p{N}])(?:(?i:[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})|(?=[A-Za-z0-9]{8})(?:(?:[A-Za-z]+\d+){2}|(?:\d+[A-Za-z]+){2})[A-Za-z0-9]*|(?=[a-f]*\d)(?=\d*[a-f])[0-9a-f]{7,}|\d{11,})(?![\p{L}\p{N}])"#

    /// Addresses and codes sound like random words and numbers (Manny, Dec 2026). A link that's an extra
    /// (alone, after a colon, in parentheses) goes without a word; one the sentence needs is a "link", in
    /// any language. A code always goes: the word before it says what it is ("the commit").
    private static func sayable(_ line: String) -> String {
        let extra = #"\s*[(\[]\s*\#(link)\s*[)\]]|(?:^|\s*[:—–])\s*\#(link)(?=\s*(?:[.,;!?]|$))"#
        let text = line.replacingOccurrences(of: extra, with: "", options: .regularExpression)
            .replacingOccurrences(of: link, with: "link", options: .regularExpression)
            .replacingOccurrences(of: #"\s*[(\[]\s*\#(code)\s*[)\]]|\s*\#(code)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        // Only its full stop was left.
        return text.contains { !$0.isWhitespace && !$0.isPunctuation } ? text : ""
    }
}

/// Reading speed as a multiple of the voice's normal pace.
public enum SpeechRate {
    /// Fine steps around the normal pace, where small changes are easy to hear.
    public static let steps: [Double] = [0.75, 0.9, 1, 1.1, 1.2, 1.3, 1.5, 2]
    public static let normal = 1.0

    public static func faster(_ rate: Double) -> Double { steps.first { $0 > rate + 0.001 } ?? steps.last! }
    public static func slower(_ rate: Double) -> Double { steps.last { $0 < rate - 0.001 } ?? steps.first! }

    /// "1.25×", "2×".
    public static func label(_ rate: Double) -> String {
        "\(rate.formatted(.number.precision(.fractionLength(0...2))))×"
    }
}

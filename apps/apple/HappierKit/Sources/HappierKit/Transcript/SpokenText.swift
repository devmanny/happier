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
        sentences(MarkdownSegments.parse(markdown))
    }

    private static func sentences(_ segments: [MarkdownSegments.Segment]) -> [String] {
        segments.flatMap { segment -> [String] in
            switch segment {
            case .prose(let text): text.split(separator: "\n").flatMap { sentences(line: String($0)) }
            case .table(let table): table.rows.flatMap { sentences(row: $0, of: table) }
            case .quote(let inner): sentences(inner)
            case .code, .command, .options, .sessions: []
            }
        }
    }

    /// Remembered: while a message is read aloud, each sentence draws it again (`marks`).
    private static func sentences(line: String) -> [String] {
        lineSentences.value(for: line) { sentences(said: sayable(plain($0))) }
    }

    private static let lineSentences = TextCache<[String]>(limit: 1_000)

    private static func sentences(row: [String], of table: MarkdownTable) -> [String] {
        spokenRow(row, of: table, clean: { sayable(plain($0)) }).map(sentences(said:)) ?? []
    }

    private static func sentences(said text: String) -> [String] {
        sentenceRanges(in: text).map { String(text[$0]) }
    }

    private static func sentenceRanges(in text: String) -> [Range<String.Index>] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        return tokenizer.tokens(for: text.startIndex..<text.endIndex).compactMap { trimmed($0, in: text) }
    }

    /// Without the white space around it; nil when there's nothing else.
    private static func trimmed(_ range: Range<String.Index>, in text: String) -> Range<String.Index>? {
        guard let first = text[range].firstIndex(where: { !$0.isWhitespace }), let last = text[range].lastIndex(where: { !$0.isWhitespace }) else { return nil }
        return first..<text.index(after: last)
    }

    /// A sentence read aloud, where it is in the text as shown.
    public struct Mark: Equatable, Sendable {
        /// Its place in `sentences(markdown:)`.
        public let sentence: Int
        public let range: Range<String.Index>
    }

    /// The sentences each segment is read in, by their number in `sentences(markdown:)`; none when it isn't read.
    public static func numbers(of segments: [MarkdownSegments.Segment], from first: Int = 0) -> [Range<Int>] {
        ranges(segments.map { sentences([$0]).count }, from: first)
    }

    /// The same, for each row of a table.
    public static func numbers(of table: MarkdownTable, from first: Int = 0) -> [Range<Int>] {
        ranges(table.rows.map { sentences(row: $0, of: table).count }, from: first)
    }

    /// The same, for each of these stretches of prose, as written.
    public static func numbers(ofProse prose: [String], from first: Int = 0) -> [Range<Int>] {
        ranges(prose.map { sentences([.prose($0)]).count }, from: first)
    }

    private static func ranges(_ counts: [Int], from first: Int) -> [Range<Int>] {
        counts.reduce(into: []) { ranges, count in
            let start = ranges.last?.upperBound ?? first
            ranges.append(start..<start + count)
        }
    }

    /// Where each sentence of `prose` is in `shown`, the same lines without their Markdown.
    public static func marks(prose: String, shown: String, from first: Int = 0) -> [Mark] {
        let written = prose.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let lines = shown.split(separator: "\n", omittingEmptySubsequences: false)
        guard written.count == lines.count else { return marks(sentences([.prose(prose)]), in: shown, shown.startIndex..<shown.endIndex, from: first) }
        return zip(zip(written, lines), numbers(ofProse: written, from: first)).flatMap { pair, numbers in
            marks(sentences(line: pair.0), in: shown, pair.1.startIndex..<pair.1.endIndex, from: numbers.lowerBound)
        }
    }

    /// The text shown splits in the same sentences, even where one is said differently (a link, a code). When it
    /// doesn't, each is where its words are, and one that isn't has what's left between its neighbours.
    private static func marks(_ said: [String], in shown: String, _ line: Range<String.Index>, from first: Int) -> [Mark] {
        guard !said.isEmpty else { return [] }
        let text = String(shown[line])
        func place(_ range: Range<String.Index>) -> Range<String.Index> {
            let start = shown.index(line.lowerBound, offsetBy: text.distance(from: text.startIndex, to: range.lowerBound))
            return start..<shown.index(start, offsetBy: text.distance(from: range.lowerBound, to: range.upperBound))
        }
        let tokens = sentenceRanges(in: text)
        if tokens.count == said.count { return zip(tokens, said.indices).map { Mark(sentence: first + $1, range: place($0)) } }

        var found: [Range<String.Index>?] = []
        var from = text.startIndex
        for sentence in said {
            let range = text.range(of: sentence, range: from..<text.endIndex)
            found.append(range)
            from = range?.upperBound ?? from
        }
        return said.indices.compactMap { index in
            let start = found[..<index].reversed().lazy.compactMap { $0 }.first?.upperBound ?? text.startIndex
            let end = found[index...].lazy.compactMap { $0 }.first?.lowerBound ?? text.endIndex
            return (found[index] ?? trimmed(start..<end, in: text)).map { Mark(sentence: first + index, range: place($0)) }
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
                parts.append(contentsOf: table.rows.compactMap { spokenRow($0, of: table, clean: clean) })
            case .quote(let inner):
                let text = from(segments: inner, clean: clean)
                if !text.isEmpty { parts.append(text) }
            case .code, .command, .options, .sessions:
                continue
            }
        }
        return parts.joined(separator: "\n")
    }

    /// A table's row in "Header: value." pairs; nil when it has nothing to say.
    private static func spokenRow(_ row: [String], of table: MarkdownTable, clean: (String) -> String) -> String? {
        let pairs = zip(table.headers, row).compactMap { header, cell -> String? in
            let value = clean(cell)
            return value.isEmpty ? nil : "\(clean(header)): \(value)."
        }
        return pairs.isEmpty ? nil : pairs.joined(separator: " ")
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

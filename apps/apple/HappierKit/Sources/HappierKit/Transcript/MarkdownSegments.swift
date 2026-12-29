import Foundation

/// A GFM table; cells keep their inline Markdown.
public struct MarkdownTable: Equatable, Sendable {
    public enum Alignment: Equatable, Sendable { case `default`, leading, center, trailing }

    public let headers: [String]
    public let rows: [[String]]
    public let alignments: [Alignment]

    public init(headers: [String], rows: [[String]], alignments: [Alignment]) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
    }
}

/// Splits agent text into prose, fenced code, GFM tables, `>` quotes and `<options>` reply
/// suggestions, following `parseMarkdownBlock.ts`. Tapping an option sends its text as a user message.
/// Lines that are only `<session>ID</session>` are the Apple app's own block: in a room an agent's
/// reply names its sessions that way (the delivery prompt teaches it) and the room shows them as cards.
public enum MarkdownSegments {
    public indirect enum Segment: Equatable, Sendable {
        case prose(String)
        /// A fenced block and the language its fence names (```` ```swift ````), if any.
        case code(String, language: String? = nil)
        /// A `!` command the agent offers the user to run: a line that is only `` `! …` `` (a list
        /// item too), or a fenced block with no language or a shell one whose code starts with `!`.
        /// Claude Code tells its agent to offer `! <command>`, and the CLI runs a message that starts
        /// with `!` in Claude's shell, so the app sends it as the user's message with one tap.
        case command(String)
        case table(MarkdownTable)
        case options([String])
        /// A `>` block; its content is Markdown of its own (another quote included).
        case quote([Segment])
        /// Sessions a reply names, one per line that is only `<session>ID</session>`; lines in a row
        /// (blank lines between them too) are one stack. The id is only letters, digits, `_` and `-`
        /// (at most 128): it goes into the session's URL path when its card is opened. Any other
        /// `<session>` line stays prose.
        case sessions([String])
    }

    /// `parse`, remembered per text: a message's views are built again on every redraw.
    public static func cached(_ source: String) -> [Segment] {
        cache.value(for: source, make: parse)
    }

    private static let cache = TextCache<[Segment]>()

    public static func parse(_ source: String) -> [Segment] {
        var segments: [Segment] = []
        var prose: [Substring] = []
        let lines = FYIMark.removed(from: source).split(separator: "\n", omittingEmptySubsequences: false)

        func flushProse() {
            let text = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !text.isEmpty { segments.append(.prose(text)) }
            prose = []
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            index += 1

            if trimmed.hasPrefix("```") {
                flushProse()
                let info = trimmed.drop { $0 == "`" }.split(whereSeparator: \.isWhitespace).first.map(String.init)
                var code: [Substring] = []
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                let source = code.joined(separator: "\n")
                let language = info.flatMap { $0.isEmpty ? nil : $0 }
                let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
                if language.map({ shellLanguages.contains($0.lowercased()) }) ?? true, isCommand(trimmedSource) {
                    segments.append(.command(trimmedSource))
                } else {
                    segments.append(.code(source, language: language))
                }
                continue
            }

            if let command = commandLine(trimmed) {
                flushProse()
                segments.append(.command(command))
                continue
            }

            if trimmed.hasPrefix(">") {
                flushProse()
                var quoted = [unquoted(trimmed)]
                while index < lines.count {
                    let next = lines[index].trimmingCharacters(in: .whitespaces)
                    guard next.hasPrefix(">") else { break }
                    quoted.append(unquoted(next))
                    index += 1
                }
                segments.append(.quote(parse(quoted.joined(separator: "\n"))))
                continue
            }

            if trimmed.contains("|"), let (table, next) = table(in: lines, from: index - 1) {
                flushProse()
                segments.append(.table(table))
                index = next
                continue
            }

            if let id = sessionId(in: trimmed) {
                if case .sessions(let ids)? = segments.last, prose.allSatisfy({ $0.allSatisfy(\.isWhitespace) }) {
                    segments[segments.count - 1] = .sessions(ids + [id])
                    prose = []
                } else {
                    flushProse()
                    segments.append(.sessions([id]))
                }
                continue
            }

            let wrapped = trimmed.hasPrefix("<options>")
            let first = option(in: line)
            if wrapped || first != nil {
                flushProse()
                var items = first.map { [$0] } ?? []
                while index < lines.count {
                    let next = lines[index]
                    if next.trimmingCharacters(in: .whitespaces) == "</options>" {
                        index += 1
                        break
                    }
                    if let item = option(in: next) {
                        items.append(item)
                    } else if !wrapped {
                        break
                    }
                    index += 1
                }
                if !items.isEmpty { segments.append(.options(items)) }
                continue
            }

            prose.append(line)
        }
        flushProse()
        return segments
    }

    private static let shellLanguages: Set<String> = ["bash", "sh", "shell", "zsh", "console"]

    /// A `!` and something to run after it.
    private static func isCommand(_ text: String) -> Bool {
        text.hasPrefix("!") && !text.dropFirst().allSatisfy(\.isWhitespace)
    }

    /// The command of a line that is only `` `! …` ``, after a list marker if it has one.
    private static func commandLine(_ trimmed: String) -> String? {
        let line = trimmed.replacing(/^(?:[-*+]|\d+\.)\s+/, with: "", maxReplacements: 1)
        guard line.count > 2, line.first == "`", line.last == "`" else { return nil }
        let code = line.dropFirst().dropLast()
        guard !code.contains("`") else { return nil }
        let command = code.trimmingCharacters(in: .whitespaces)
        return isCommand(command) ? command : nil
    }

    /// A quote line without its `>` marker and the one space after it.
    private static func unquoted(_ line: String) -> String {
        let rest = line.dropFirst()
        return String(rest.first == " " ? rest.dropFirst() : rest)
    }

    /// `parseTable`: consecutive lines with pipes whose second line is a `|---|` separator.
    private static func table(in lines: [Substring], from start: Int) -> (MarkdownTable, Int)? {
        var end = start
        while end < lines.count, lines[end].contains("|") { end += 1 }
        guard end - start >= 2 else { return nil }
        let separator = lines[start + 1].trimmingCharacters(in: .whitespaces)
        guard separator.contains("-"), separator.allSatisfy({ "|-:= \t".contains($0) }) else { return nil }
        let headers = cells(lines[start])
        guard !headers.isEmpty else { return nil }
        let separatorCells = cells(lines[start + 1][...])
        let alignments = headers.indices.map { column -> MarkdownTable.Alignment in
            let cell = column < separatorCells.count ? separatorCells[column] : ""
            switch (cell.hasPrefix(":"), cell.hasSuffix(":")) {
            case (true, true): return .center
            case (true, false): return .leading
            case (false, true): return .trailing
            case (false, false): return .default
            }
        }
        let rows = lines[(start + 2)..<end]
            .map { line -> [String] in
                var row = cells(line)
                while row.count < headers.count { row.append("") }
                return row
            }
        return (MarkdownTable(headers: headers, rows: rows, alignments: alignments), end)
    }

    /// GFM cells: `\|` is a literal pipe; leading/trailing pipe artifacts are dropped.
    private static func cells(_ line: Substring) -> [String] {
        var cells: [String] = []
        var current = ""
        var characters = line.trimmingCharacters(in: .whitespaces)[...]
        while let character = characters.popFirst() {
            if character == "\\", characters.first == "|" {
                current.append("|")
                characters.removeFirst()
            } else if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        if cells.first == "" { cells.removeFirst() }
        if cells.last == "" { cells.removeLast() }
        return cells
    }

    /// The id of a `<session>ID</session>` line, when it is a plain one (`Segment.sessions`).
    private static func sessionId(in trimmed: String) -> String? {
        guard trimmed.hasPrefix("<session>"), trimmed.hasSuffix("</session>") else { return nil }
        let id = trimmed.dropFirst(9).dropLast(10)
        guard (1...128).contains(id.count),
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
        return String(id)
    }

    private static func option(in line: Substring) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("<option>"), trimmed.hasSuffix("</option>"), trimmed.count >= 17 else { return nil }
        return String(trimmed.dropFirst(8).dropLast(9))
    }
}

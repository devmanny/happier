import Foundation
import Testing
@testable import HappierKit

/// Lighting the sentence being read aloud: each one in the text as shown, and the scroll that keeps it in sight.
@Suite struct ReadingMarksTests {
    /// Each sentence's words as shown, by its number in `SpokenText.sentences`.
    private func lit(_ prose: String, shown: String, from first: Int = 0) -> [Int: String] {
        Dictionary(uniqueKeysWithValues: SpokenText.marks(prose: prose, shown: shown, from: first).map { ($0.sentence, String(shown[$0.range])) })
    }

    @Test func eachSentenceIsFoundInTheTextAsShown() {
        #expect(lit("Ya quedó. Es el **jueves a las 11** en su oficina.\nLleva los recibos.",
                    shown: "Ya quedó. Es el jueves a las 11 en su oficina.\nLleva los recibos.", from: 4)
            == [4: "Ya quedó.", 5: "Es el jueves a las 11 en su oficina.", 6: "Lleva los recibos."])
        // The same words twice are two sentences, each in its place.
        let marks = SpokenText.marks(prose: "Listo. Listo.", shown: "Listo. Listo.")
        #expect(marks.map(\.sentence) == [0, 1])
        #expect(marks[0].range.upperBound <= marks[1].range.lowerBound)
    }

    @Test func aSentenceSaidDifferentlyIsStillFound() {
        // Said "Open the link when you can.": its address isn't read.
        #expect(lit("Ya está. Open https://a.com/x1 when you can. Gracias.", shown: "Ya está. Open https://a.com/x1 when you can. Gracias.")
            == [0: "Ya está.", 1: "Open https://a.com/x1 when you can.", 2: "Gracias."])
        // The commit's code goes without a word.
        #expect(lit("Quedó en el commit 7db1a5cc5aa. Ya puedes probar.", shown: "Quedó en el commit 7db1a5cc5aa. Ya puedes probar.")
            == [0: "Quedó en el commit 7db1a5cc5aa.", 1: "Ya puedes probar."])
    }

    @Test func aLineThatIsNotReadHasNoMark() {
        #expect(lit("Mira:\nhttps://a.com/x1/y\nListo.", shown: "Mira:\nhttps://a.com/x1/y\nListo.") == [0: "Mira:", 1: "Listo."])
    }

    @Test func theNumbersAreThoseOfTheReading() {
        let markdown = """
        # Plan
        Uno. Dos.

        ```swift
        let a = 1. No se lee.
        ```

        - Tres.
        - 4. Cuatro.

        | Día | Hora |
        |---|---|
        | Lunes | 9 |
        | Martes | 10 |

        > Cita. Otra.

        Fin.
        """
        let segments = MarkdownSegments.parse(markdown)
        let sentences = SpokenText.sentences(markdown: markdown)
        let firsts = SpokenText.numbers(of: segments).map(\.lowerBound)
        func first(where match: (MarkdownSegments.Segment) -> Bool) -> String? { segments.firstIndex(where: match).map { sentences[firsts[$0]] } }
        #expect(firsts.count == segments.count)
        #expect(sentences[firsts[0]] == "Plan")
        #expect(first { if case .prose(let text) = $0 { text.contains("Tres") } else { false } } == "Tres.")
        #expect(first { if case .quote = $0 { true } else { false } } == "Cita.")
        #expect(first { if case .prose(let text) = $0 { text.contains("Fin") } else { false } } == "Fin.")
        guard let at = segments.firstIndex(where: { if case .table = $0 { true } else { false } }), case .table(let table) = segments[at] else {
            Issue.record("no table")
            return
        }
        let rows = SpokenText.numbers(of: table, from: firsts[at])
        #expect(rows.map { sentences[$0].joined(separator: " ") } == ["Día: Lunes. Hora: 9.", "Día: Martes. Hora: 10."])
        // Line by line, as the prose is drawn.
        let lines = ["Uno. Dos.", "- Tres.", "- 4. Cuatro.", "Fin."]
        let numbers = SpokenText.numbers(ofProse: lines, from: 1)
        #expect(numbers[0] == 1..<3 && numbers[1] == 3..<4)
        #expect(numbers[2].count == SpokenText.sentences(markdown: "- 4. Cuatro.").count && numbers[3].count == 1)
        #expect(SpokenText.numbers(of: [.code("let a = 1")], from: 7) == [7..<7])
    }

    // MARK: Keeping it in sight

    /// 600 points in sight of 3,000, 100 under the header, from `y`.
    private func view(from y: Double) -> ChatScroll.Geometry {
        ChatScroll.Geometry(offsetY: y - 100, containerHeight: 600, contentHeight: 3_000, topInset: 100)
    }

    @Test func theScreenOnlyMovesWhenTheSentenceIsOutOfSight() throws {
        #expect(ChatScroll.target(showing: 1_100, to: 1_160, in: view(from: 1_000)) == nil)
        #expect(ChatScroll.target(showing: 1_540, to: 1_600, in: view(from: 1_000)) == nil)
        // Under the player: it goes near the top, with room for what follows.
        let down = try #require(ChatScroll.target(showing: 1_580, to: 1_640, in: view(from: 1_000)))
        #expect(down < 1_580 && down > 1_580 - 200)
        #expect(ChatScroll.target(showing: 1_640, to: 1_700, in: view(from: down)) == nil)
        // Above, going back.
        let up = try #require(ChatScroll.target(showing: 700, to: 760, in: view(from: 1_000)))
        #expect(up < 700 && up > 500)
    }

    @Test func itNeverScrollsPastTheEndsNorForNothing() {
        #expect(ChatScroll.target(showing: 2_950, to: 2_990, in: view(from: 2_000)) == 2_400)
        #expect(ChatScroll.target(showing: 5, to: 40, in: view(from: 500)) == 0)
        // Taller than the screen, and already read from its top.
        #expect(ChatScroll.target(showing: 1_390, to: 2_100, in: view(from: 1_300)) == nil)
    }
}

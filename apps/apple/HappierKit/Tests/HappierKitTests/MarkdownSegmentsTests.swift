import Testing
@testable import HappierKit

/// Mirrors `apps/ui/sources/components/markdown/parseMarkdownBlock.ts` (options + fenced code).
/// The `<session>` block is the Apple app's own: only it renders rooms, where an agent's reply
/// names one of its sessions that way (`buildRoomDeliveryPrompt` teaches it).
@Suite struct MarkdownSegmentsTests {
    @Test func extractsWrappedOptionsBlock() {
        let text = """
        Done. What next?

        <options>
            <option>Commit and push</option>
            <option>Run the tests</option>
        </options>
        """
        #expect(MarkdownSegments.parse(text) == [.prose("Done. What next?"), .options(["Commit and push", "Run the tests"])])
    }

    @Test func acceptsBareOptionLinesAndStopsAtProse() {
        let text = "<option>Yes</option>\n<option>No</option>\nThanks"
        #expect(MarkdownSegments.parse(text) == [.options(["Yes", "No"]), .prose("Thanks")])
    }

    @Test func optionsInsideCodeFencesStayCode() {
        let text = "```xml\n<options>\n<option>A</option>\n</options>\n```"
        #expect(MarkdownSegments.parse(text) == [.code("<options>\n<option>A</option>\n</options>", language: "xml")])
    }

    /// Claude Code tells its agent to offer the user `! <command>` to run something themselves; the
    /// CLI runs a message that starts with `!` in Claude's shell, so the app can send it with one tap.
    @Test func aLineThatIsOnlyABangCommandIsACommand() {
        let text = """
        Send it from here:

          `! python3 -I /tmp/send.py /tmp/link.txt`

        - `! echo hola`
        Expires at 11:01.
        """
        #expect(MarkdownSegments.parse(text) == [
            .prose("Send it from here:"),
            .command("! python3 -I /tmp/send.py /tmp/link.txt"),
            .command("! echo hola"),
            .prose("Expires at 11:01."),
        ])
    }

    @Test func aFencedBangCommandIsACommandAndOtherCodeStaysCode() {
        #expect(MarkdownSegments.parse("```\n! gcloud auth login\n```") == [.command("! gcloud auth login")])
        #expect(MarkdownSegments.parse("```bash\n!ls -la\n```") == [.command("!ls -la")])
        #expect(MarkdownSegments.parse("```swift\n!flag\n```") == [.code("!flag", language: "swift")])
        #expect(MarkdownSegments.parse("```\necho hola\n```") == [.code("echo hola", language: nil)])
    }

    @Test func aBangCommandInsideASentenceOrOtherCodeStaysProse() {
        #expect(MarkdownSegments.parse("Type `! gcloud auth login` and wait.") == [.prose("Type `! gcloud auth login` and wait.")])
        #expect(MarkdownSegments.parse("`echo hola`") == [.prose("`echo hola`")])
        #expect(MarkdownSegments.parse("`!` alone") == [.prose("`!` alone")])
        #expect(MarkdownSegments.parse("`! one` `! two`") == [.prose("`! one` `! two`")])
    }

    @Test func emptyOptionsBlockIsDropped() {
        #expect(MarkdownSegments.parse("Hi\n<options>\n</options>") == [.prose("Hi")])
    }

    @Test func parsesGFMTablesBetweenProse() {
        let text = """
        Lo que se ve ahora:

        | Conversación | ¿Burbuja? |
        |---|---|
        | GasCorp | **Sí** |
        | Clonar repos (esta) | No: igual que en la RN |

        Listo.
        """
        #expect(MarkdownSegments.parse(text) == [
            .prose("Lo que se ve ahora:"),
            .table(MarkdownTable(headers: ["Conversación", "¿Burbuja?"],
                                 rows: [["GasCorp", "**Sí**"], ["Clonar repos (esta)", "No: igual que en la RN"]],
                                 alignments: [.default, .default])),
            .prose("Listo."),
        ])
    }

    @Test func gfmRowsWithoutOuterPipesKeepTheirCells() {
        let text = "Name | Value\n--- | ---\nManny | 1\nWen | 2"
        #expect(MarkdownSegments.parse(text) == [
            .table(MarkdownTable(headers: ["Name", "Value"], rows: [["Manny", "1"], ["Wen", "2"]], alignments: [.default, .default])),
        ])
    }

    @Test func tableAlignmentEscapedPipesAndShortRows() {
        let text = """
        | Name | Value | Note |
        |:--|:-:|--:|
        | a \\| b | 1 |
        """
        #expect(MarkdownSegments.parse(text) == [
            .table(MarkdownTable(headers: ["Name", "Value", "Note"], rows: [["a | b", "1", ""]],
                                 alignments: [.leading, .center, .trailing])),
        ])
    }

    @Test func quotesAreTheirOwnBlockAndCanNest() {
        let source = "Intro\n> Cómo se decide\n> Complementa a **RELEASE**\n>\n> > anidada\nDespués"
        #expect(MarkdownSegments.parse(source) == [
            .prose("Intro"),
            .quote([.prose("Cómo se decide\nComplementa a **RELEASE**"), .quote([.prose("anidada")])]),
            .prose("Después"),
        ])
        // Inside a code fence it is just code.
        #expect(MarkdownSegments.parse("```\n> not a quote\n```") == [.code("> not a quote")])
    }

    @Test func pipesWithoutASeparatorStayProse() {
        #expect(MarkdownSegments.parse("a | b\nc | d") == [.prose("a | b\nc | d")])
    }

    @Test func sessionLinesBecomeACardStackBetweenProse() {
        let text = "I'm in two sessions:\n<session>cmabc1</session>\n  <session>cm_abc-2</session>  \nAnd Julián checked the login."
        #expect(MarkdownSegments.parse(text) == [
            .prose("I'm in two sessions:"),
            .sessions(["cmabc1", "cm_abc-2"]),
            .prose("And Julián checked the login."),
        ])
    }

    @Test func blankLinesBetweenSessionLinesKeepOneStack() {
        let text = "Working on:\n\n<session>one</session>\n\n<session>two</session>\n\nThat's all."
        #expect(MarkdownSegments.parse(text) == [.prose("Working on:"), .sessions(["one", "two"]), .prose("That's all.")])
    }

    @Test func sessionTagsInsideCodeFencesStayCode() {
        #expect(MarkdownSegments.parse("```\n<session>cmabc1</session>\n```") == [.code("<session>cmabc1</session>")])
    }

    /// The id goes into the session's URL path (`HappierAPI.session(id:)`) when the card is opened:
    /// anything but a plain id stays text.
    @Test func aSessionTagThatIsNotASafeIdStaysProse() {
        for line in ["<session>Fixing login</session>", "<session>../machines</session>", "<session>a/b</session>",
                     "<session>a?b=c</session>", "<session></session>", "<session>\(String(repeating: "a", count: 129))</session>",
                     "See <session>cmabc1</session>", "<session>cmabc1</session> and more"] {
            #expect(MarkdownSegments.parse(line) == [.prose(line)])
        }
        let longest = String(repeating: "a", count: 128)
        #expect(MarkdownSegments.parse("<session>\(longest)</session>") == [.sessions([longest])])
    }
}

@Suite struct MarkdownCacheTests {
    @Test func remembersEachTextsSegments() {
        let text = "# Title\n\nSome **bold** text\n\n```swift\nlet x = 1\n```\n- one\n- two"
        #expect(MarkdownSegments.cached(text) == MarkdownSegments.parse(text))
        #expect(MarkdownSegments.cached(text) == MarkdownSegments.parse(text))
        #expect(MarkdownSegments.cached(text + "!") == MarkdownSegments.parse(text + "!"))
    }
}

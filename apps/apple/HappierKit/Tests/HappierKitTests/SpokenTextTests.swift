import Testing
@testable import HappierKit

/// "Speak" reads what the bubble shows, not its Markdown source.
@Suite struct SpokenTextTests {
    @Test func readsProseWithoutMarkdownSyntax() {
        let text = """
        ## Resumen
        Ya quedó **todo** listo con `happier` y [la guía](https://x.dev).

        - Primer punto
        - Segundo punto
        """
        #expect(SpokenText.from(markdown: text) == "Resumen\nYa quedó todo listo con happier y la guía.\nPrimer punto\nSegundo punto")
    }

    @Test func readsTablesRowByRowAndSkipsCodeAndOptions() {
        let text = """
        Estado:

        | Conversación | ¿Burbuja? |
        |---|---|
        | GasCorp | **Sí** |

        ```swift
        let x = 1
        ```
        <options>
        <option>Sí</option>
        </options>
        """
        #expect(SpokenText.from(markdown: text) == "Estado:\nConversación: GasCorp. ¿Burbuja?: Sí.")
    }

    @Test func sessionCardsAreNotReadAloud() {
        let text = "Ando en dos sesiones:\n<session>cmabc1</session>\n<session>cmabc2</session>\nY ya quedó."
        #expect(SpokenText.from(markdown: text) == "Ando en dos sesiones:\nY ya quedó.")
    }

    @Test func readsInSentencesForSkipping() {
        let text = "## Resumen\nYa quedó listo. ¿Lo pruebas? Sí.\n\n- Primer punto"
        #expect(SpokenText.sentences(markdown: text) == ["Resumen", "Ya quedó listo.", "¿Lo pruebas?", "Sí.", "Primer punto"])
        #expect(SpokenText.sentences(markdown: "```\ncode\n```").isEmpty)
    }

    /// Manny, Dec 2026: an address read aloud is random words and numbers.
    @Test(arguments: [
        // Something extra: not a word about it.
        ("Te dejo el PR: https://github.com/devmanny/happier/pull/30", ["Te dejo el PR"]),
        ("Te dejo el PR: https://github.com/devmanny/happier/pull/30. Dime si te gusta.", ["Te dejo el PR.", "Dime si te gusta."]),
        ("Ya quedó (https://x.dev/a?b=1&c=2).", ["Ya quedó."]),
        ("Mira:\n- https://x.dev/9f3a\n- <https://x.dev/77b1>\n\nListo", ["Mira:", "Listo"]),
        ("PR 30: **[https://x.dev/pull/30](https://x.dev/pull/30)**", ["PR 30"]),
        // The sentence needs it.
        ("Abre https://x.dev/a.b/c-1?q=%20z y dime.", ["Abre link y dime."]),
        ("Entra a www.x.dev/login, por favor.", ["Entra a link, por favor."]),
        ("Está en happier.nomada.cloud/s/cmabc123", ["Está en link"]),
        ("Corre en `http://localhost:3000/`", ["Corre en link"]),
        // What the link is called, and what only looks like one, are words.
        ("Es [la guía](https://x.dev/9f3a).", ["Es la guía."]),
        ("Usa Node.js/Bun y/o nomada.cloud, 24/7.", ["Usa Node.js/Bun y/o nomada.cloud, 24/7."]),
        ("Escribe a ana@x.com/ventas", ["Escribe a ana@x.com/ventas"]),
    ])
    func linksAreNotReadOut(markdown: String, spoken: [String]) {
        #expect(SpokenText.sentences(markdown: markdown) == spoken)
    }

    @Test func aCellWithOnlyALinkIsNotReadButTheTextShownKeepsIt() {
        let table = "| PR | Enlace |\n|---|---|\n| Reloj | https://x.dev/pull/30 |"
        #expect(SpokenText.sentences(markdown: table) == ["PR: Reloj."])
        #expect(SpokenText.pieces(markdown: "https://x.dev/pull/30").isEmpty)
        // The watch shows this one.
        #expect(SpokenText.from(markdown: "PR: https://x.dev/pull/30") == "PR: https://x.dev/pull/30")
    }

    /// The same goes for ids, hashes and long numbers (Manny, Dec 2026): the word before says what they are.
    @Test(arguments: [
        ("El commit `dafb7d0d43b` ya está.", ["El commit ya está."]),
        ("La sesión cmxy8dznn6ttoo6019v19ec86 (3baf87c1-de1f-492b-8549-eeaca7f43d74) falló.", ["La sesión falló."]),
        ("Son 49a3fe414f0, 4862837dbd1 y listo.", ["Son, y listo."]),
        ("ID: cmxy8dznn6ttoo6019v19ec86\n\ncmxy8dznn6ttoo6019v19ec86.\n\nVersión 202612272321.", ["ID:", "Versión."]),
        // Words with numbers, sizes, prices and phone numbers aren't codes.
        ("Cupón FALL140 en python3, 1920x1080, 1,250,000 pesos.", ["Cupón FALL140 en python3, 1920x1080, 1,250,000 pesos."]),
        ("Llama al 5512345678 del iPhone19,7 a las 10:42.", ["Llama al 5512345678 del iPhone19,7 a las 10:42."]),
        ("La fachada del Decadente quedó.", ["La fachada del Decadente quedó."]),
    ])
    func codesAreNotReadOut(markdown: String, spoken: [String]) {
        #expect(SpokenText.sentences(markdown: markdown) == spoken)
        #expect(!SpokenText.from(markdown: markdown).isEmpty)
    }

    @Test func speedStepsUpAndDownWithinRange() {
        // Fine steps around the normal pace.
        #expect(SpeechRate.faster(1) == 1.1)
        #expect(SpeechRate.faster(1.1) == 1.2)
        #expect(SpeechRate.slower(1) == 0.9)
        #expect(SpeechRate.faster(SpeechRate.steps.last!) == SpeechRate.steps.last!)
        #expect(SpeechRate.slower(SpeechRate.steps.first!) == SpeechRate.steps.first!)
        // A stored value between steps moves to the neighbouring step.
        #expect(SpeechRate.faster(1.05) == 1.1)
        #expect(SpeechRate.slower(1.05) == 1)
        #expect(SpeechRate.label(1.1) == "1.1×")
        #expect(SpeechRate.label(2) == "2×")
    }
}

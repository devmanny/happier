import HappierKit
import SwiftUI

/// Following with your eyes a message that's read aloud: the sentence being said keeps its light and the rest of the
/// message goes dimmer (Manny chose it over a marker, Dec 2026). By sentences, not by words: that would flicker.
enum ReadingLight {
    /// How much of its light the rest keeps.
    static let dimmed = 0.4
    static let animation = Animation.smooth(duration: 0.35)
}

extension EnvironmentValues {
    /// The sentence of this message being read aloud (`SpokenText.sentences`); nil when it isn't.
    @Entry var sentenceRead: Int? = nil
    /// Told where that sentence is, for the conversation to keep it in sight.
    @Entry var readingPlace: ReadingPlace? = nil
}

/// Where the sentence being read is in the conversation's content (`ReadingPlace.content`), whatever the scroll.
@MainActor
final class ReadingPlace {
    nonisolated static let content = "chat-content"
    struct Spot: Equatable {
        let sentence: Int
        let top: CGFloat
        let bottom: CGFloat
    }

    var moved: (Spot) -> Void = { _ in }
}

extension View {
    /// Part of a message with these sentences in it (none for code, say): dimmer while another one is read.
    func litWhenRead(_ sentences: Range<Int> = 0..<0) -> some View { modifier(LitWhenRead(sentences: sentences)) }

    /// Where this is, when it holds the sentence being read.
    func reportsReading(_ sentences: Range<Int>) -> some View { modifier(ReportsReading(sentences: sentences)) }
}

private struct LitWhenRead: ViewModifier {
    let sentences: Range<Int>
    @Environment(\.sentenceRead) private var sentenceRead

    func body(content: Content) -> some View {
        content
            .opacity(sentenceRead.map { sentences.contains($0) } ?? true ? 1 : ReadingLight.dimmed)
            .animation(ReadingLight.animation, value: sentenceRead)
    }
}

private struct ReportsReading: ViewModifier {
    let sentences: Range<Int>
    @Environment(\.sentenceRead) private var sentenceRead
    @Environment(\.readingPlace) private var place

    func body(content: Content) -> some View {
        content.background {
            if let place, let sentenceRead, sentences.contains(sentenceRead) {
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .named(ReadingPlace.content))
                    Color.clear.onChange(of: ReadingPlace.Spot(sentence: sentenceRead, top: frame.minY, bottom: frame.maxY), initial: true) { _, spot in
                        place.moved(spot)
                    }
                }
            }
        }
    }
}

/// Lines of a message while it's read aloud. `marks` are its sentences, by their number.
struct TextBeingRead: View {
    let text: AttributedString
    let marks: [SpokenText.Mark]
    let sentence: Int
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.readingPlace) private var place
    /// The rest dims as the reading reaches the message, instead of all at once.
    @State private var dim = 0.0

    var body: some View {
        PencilLinks.joined(Self.pieces(text, marks))
            .textRenderer(SentenceLight(sentence: Double(sentence), dim: dim * (1 - (contrast == .increased ? 0.65 : ReadingLight.dimmed))))
            .animation(ReadingLight.animation, value: sentence)
            .onAppear { withAnimation(ReadingLight.animation) { dim = 1 } }
            .backgroundPreferenceValue(Text.LayoutKey.self) { layouts in
                if let place, marks.contains(where: { $0.sentence == sentence }) {
                    GeometryReader { proxy in
                        Color.clear.onChange(of: spot(layouts, in: proxy), initial: true) { _, spot in
                            if let spot { place.moved(spot) }
                        }
                    }
                }
            }
            .opensLinksForPencil()
    }

    private func spot(_ layouts: Text.LayoutKey.Value, in proxy: GeometryProxy) -> ReadingPlace.Spot? {
        let lines = layouts.flatMap { anchored in
            anchored.layout.filter { line in line.contains { $0[Sentence.self]?.number == sentence } }
                .map { $0.typographicBounds.rect.offsetBy(dx: 0, dy: proxy[anchored.origin].y) }
        }
        guard let top = lines.map(\.minY).min(), let bottom = lines.map(\.maxY).max() else { return nil }
        let start = proxy.frame(in: .named(ReadingPlace.content)).minY
        return ReadingPlace.Spot(sentence: sentence, top: start + top, bottom: start + bottom)
    }

    /// The text split where sentences and links start and end, each piece with its own.
    private static func pieces(_ text: AttributedString, _ marks: [SpokenText.Mark]) -> [Text] {
        let shown = String(text.characters)
        func index(_ at: String.Index) -> AttributedString.Index {
            text.index(text.startIndex, offsetByCharacters: shown.distance(from: shown.startIndex, to: at))
        }
        var pieces: [Text] = []
        var end = shown.startIndex
        for mark in marks where mark.range.lowerBound >= end {
            if end < mark.range.lowerBound { pieces += PencilLinks.marked(AttributedString(text[index(end)..<index(mark.range.lowerBound)])) }
            pieces += PencilLinks.marked(AttributedString(text[index(mark.range.lowerBound)..<index(mark.range.upperBound)]))
                .map { $0.customAttribute(Sentence(number: mark.sentence)) }
            end = mark.range.upperBound
        }
        if end < shown.endIndex { pieces += PencilLinks.marked(AttributedString(text[index(end)...])) }
        return pieces
    }
}

private struct Sentence: TextAttribute {
    let number: Int
}

/// Goes from one sentence to the next: the light leaves one as it reaches the other.
private struct SentenceLight: TextRenderer {
    var sentence: Double
    var dim: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(sentence, dim) }
        set { (sentence, dim) = (newValue.first, newValue.second) }
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                let light = run[Sentence.self].map { max(0, 1 - abs(Double($0.number) - sentence)) } ?? 0
                var context = context
                context.opacity = 1 - dim * (1 - light)
                context.draw(run)
            }
        }
    }
}

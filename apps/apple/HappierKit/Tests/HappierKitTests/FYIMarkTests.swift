import Foundation
import Testing
@testable import HappierKit

/// `<fyi>` on a message's first line: the agent says it's only for the record, so it isn't read aloud.
struct FYIMarkTests {
    @Test(arguments: ["<fyi>\nThe child goes on.", "\n<FYI/>\nThe child goes on.", "<fyi> The child goes on.", "<fyi>\nThe child goes on.\n</fyi>"])
    func theMarkIsNeverShownNorSaid(text: String) {
        #expect(FYIMark.isOn(text))
        #expect(MarkdownSegments.parse(text) == [.prose("The child goes on.")])
        #expect(SpokenText.from(markdown: text) == "The child goes on.")
        #expect(SpokenText.sentences(markdown: text) == ["The child goes on."])
    }

    @Test func onlyAtTheStartOfAMessageThatAsksNothing() {
        #expect(!FYIMark.isOn("I'd use `<fyi>` here."))
        #expect(!FYIMark.isOn("<fyidata>\nx"))
        // It asks something: you have to hear it, whatever the mark says.
        let asks = "<fyi>\nShall I go on?\n\n<options>\n<option>Yes</option>\n</options>"
        #expect(!FYIMark.isOn(asks))
        #expect(MarkdownSegments.parse(asks) == [.prose("Shall I go on?"), .options(["Yes"])])
        // Quoted or in code it's text like any other.
        #expect(MarkdownSegments.parse("Like this:\n<fyi>") == [.prose("Like this:\n<fyi>")])
    }
}

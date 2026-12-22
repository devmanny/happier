import Foundation
import Testing
@testable import HappierKit

/// Each window says which conversation it shows. Saying it again must not hold it open twice, and
/// a conversation on screen in several windows (Mac, iPad) keeps its live work (pending refresh,
/// read marks) until the last of them shows something else.
struct OpenSessionsTests {
    @Test func aWindowShowsOneConversationHoweverOftenItSaysSo() {
        var open = OpenSessions()
        let window = UUID()
        let first = open.show("a", in: window)
        let again = open.show("a", in: window)
        #expect(first && !again)
        #expect(Array(open) == ["a"])
        _ = open.show("b", in: window)
        #expect(!open.contains("a"))
        #expect(Array(open) == ["b"])
        _ = open.show(nil, in: window)
        #expect(Array(open).isEmpty)
    }

    @Test func staysOpenUntilEveryWindowLeavesIt() {
        var open = OpenSessions()
        let (first, second) = (UUID(), UUID())
        _ = open.show("a", in: first)
        _ = open.show("a", in: second)
        #expect(Array(open) == ["a"])
        _ = open.show(nil, in: first)
        #expect(open.contains("a"))
        _ = open.show("b", in: second)
        #expect(!open.contains("a"))
    }
}

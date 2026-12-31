import Testing
@testable import HappierKit

/// A session's bar keeps its title in view: at most three buttons beside it, two in a
/// narrow bar. Everything else is in the ⓘ menu, which is always there.
struct SessionToolbarLayoutTests {
    @Test func atMostThreeButtonsAndTwoInANarrowBar() {
        let wide = SessionToolbarLayout.slots(isNarrow: false)
        let narrow = SessionToolbarLayout.slots(isNarrow: true)
        #expect(wide.count <= 3)
        #expect(narrow.count <= 2)
        #expect(wide.contains(.details) && narrow.contains(.details))
    }

    /// On an iPhone, and in a small iPad window, the bar is the title and ⓘ (Manny, Dec 2026); the usage comes out when it's running out.
    @Test func usageShowsInANarrowBarOnlyWhenItRunsOut() {
        #expect(SessionToolbarLayout.slots(isNarrow: true) == [.details])
        #expect(SessionToolbarLayout.slots(isNarrow: true, usage: [0.79, nil]) == [.details])
        #expect(SessionToolbarLayout.slots(isNarrow: true, usage: [0.2, 0.8]) == [.usage, .details])
        #expect(SessionToolbarLayout.slots(isNarrow: false, usage: [0.1]).contains(.usage))
    }

    @Test func whatLeavesTheBarIsInTheMenu() {
        for isNarrow in [false, true] {
            let bar = SessionToolbarLayout.slots(isNarrow: isNarrow)
            #expect(SessionToolbarLayout.readAloudInMenu(isNarrow: isNarrow) == !bar.contains(.readAloud))
        }
    }
}

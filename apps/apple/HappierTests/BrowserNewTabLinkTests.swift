import WebKit
import XCTest
@testable import Happier

/// A link that opens a new tab (`target=_blank`, `window.open`) opened it behind the page on
/// screen when that page was a session's tab, so tapping it seemed to do nothing.
@MainActor
final class BrowserNewTabLinkTests: XCTestCase {
    private let link = URL(string: "https://example.invalid/next")!

    func testALinkTappedInTheSessionTabOnScreenShowsItsNewTab() {
        let browser = BrowserModel()
        browser.showTab(for: "s1")
        let page = try! XCTUnwrap(browser.selectedTab)
        browser.tabDisplayed(page.id, true)

        let opened = browser.openNewTabLink(link, from: page.webView)

        XCTAssertEqual(browser.selectedTabId, opened?.id)
        XCTAssertEqual(opened?.sessionId, "s1", "it stays the session's, so its agent can keep working with it")
    }

    func testANewTabFromASessionTabNobodyIsLookingAtOpensBehind() {
        let browser = BrowserModel()
        let shown = browser.newTab()
        browser.tabDisplayed(shown.id, true)
        browser.showTab(for: "s1")
        let background = try! XCTUnwrap(browser.tabs.first { $0.sessionId == "s1" })
        browser.selectedTabId = shown.id

        let opened = browser.openNewTabLink(link, from: background.webView)

        XCTAssertNotNil(opened)
        XCTAssertEqual(browser.selectedTabId, shown.id)
    }

    func testANewTabTheAgentOpensInThePageOnScreenDoesNotTakeOverTheView() {
        let browser = BrowserModel()
        browser.showTab(for: "s1")
        let page = try! XCTUnwrap(browser.selectedTab)
        browser.tabDisplayed(page.id, true)
        page.noteAgentActivity()

        let opened = browser.openNewTabLink(link, from: page.webView)

        XCTAssertNotNil(opened)
        XCTAssertEqual(browser.selectedTabId, page.id)
    }
}

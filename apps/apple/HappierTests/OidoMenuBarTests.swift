import XCTest
@testable import Happier
@testable import HappierKit

/// The Mac's menu bar item sets Oído's "Show in Menu Bar" again whenever the app updates its
/// scenes. Written to the defaults each time, the unchanged value redrew every view storing a
/// setting there, which updated the scenes again: with a window open, a core stayed busy.
@MainActor
final class OidoMenuBarTests: XCTestCase {
    private final class Writes: @unchecked Sendable {
        var count = 0
    }

    func testOnlyAChangeToShowInMenuBarIsWrittenToTheDefaults() {
        let oido = OidoController(store: HappierStore(server: URL(string: "https://example.invalid")!))
        let original = oido.showInMenuBar
        let writes = Writes()
        let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in
            writes.count += 1
        }
        defer {
            NotificationCenter.default.removeObserver(observer)
            oido.showInMenuBar = original
        }

        oido.showInMenuBar = original
        XCTAssertEqual(writes.count, 0, "Setting the same value must leave the defaults alone")

        oido.showInMenuBar = !original
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(UserDefaults.standard.object(forKey: "oido.showInMenuBar") as? Bool, !original)
    }
}

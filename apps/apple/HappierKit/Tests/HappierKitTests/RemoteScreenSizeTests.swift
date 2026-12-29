import CoreGraphics
import Foundation
@testable import HappierKit
import Testing

struct RemoteScreenSizeTests {
    static let original = RemoteScreenSize(width: 3440, height: 1440)
    /// What a real 3440×1440 monitor offers (Dec 2026).
    static let ultrawide: [RemoteScreenSize] = [(3440, 1440), (2560, 1080), (2560, 1440), (2048, 858), (1920, 1080), (1920, 804), (1720, 720), (1680, 1050),
        (1600, 670), (1600, 1200), (1600, 900), (1440, 900), (1344, 1008), (1344, 562), (1280, 800), (1280, 1024), (1280, 536), (1280, 960), (1280, 720),
        (1152, 864), (1024, 768), (800, 600)].map { RemoteScreenSize(width: $0.0, height: $0.1) }
        + [(1720, 720), (1280, 720), (1280, 540), (960, 540), (840, 525), (800, 600)].map { RemoteScreenSize(width: $0.0, height: $0.1, retina: true) }

    private func menu(_ width: CGFloat, _ height: CGFloat) -> RemoteScreenSizeMenu {
        RemoteScreenSizeMenu(sizes: Self.ultrawide, original: Self.original, viewport: CGSize(width: width, height: height))
    }

    @Test func aPhoneIsOfferedTheWideSizeWithTheBiggestLetters() {
        // The same whichever way it's held: a Mac's screen is always wide.
        #expect(menu(956, 440).suggested == .init(width: 1720, height: 720, retina: true))
        #expect(menu(440, 956).suggested == .init(width: 1720, height: 720, retina: true))
    }

    @Test func anIPadIsOfferedOneOfItsShapeAndAboutItsSize() {
        #expect(menu(1180, 820).suggested == .init(width: 1152, height: 864))
    }

    @Test func theRestGoFromBigLettersToMoreRoomWithoutRepeats() {
        let menu = menu(956, 440)
        let widths = menu.others.map(\.width)
        #expect(widths == widths.sorted())
        #expect(!menu.others.contains(Self.original) && !menu.others.contains { $0 == menu.suggested })
        // One entry for a size it has both plain and sharp: the sharp one.
        #expect(menu.others.filter { $0.width == 1280 && $0.height == 720 } == [.init(width: 1280, height: 720, retina: true)])
        // Too small for a Mac's windows.
        #expect(!menu.others.contains { $0.height < 700 || $0.width < 1_000 })
    }

    @Test func aDisplayWithOneSizeHasNothingToChoose() {
        let only = RemoteScreenSize(width: 1920, height: 1080)
        let menu = RemoteScreenSizeMenu(sizes: [only], original: only, viewport: CGSize(width: 956, height: 440))
        #expect(menu.suggested == nil && menu.others.isEmpty)
    }

    @Test func anOlderMacsDisplayHasNoSizes() throws {
        let old: JSONValue = ["id": 1, "name": "x", "width": 1920, "height": 1080, "scale": 1, "main": true]
        #expect(try old.decode(RemoteScreenDisplay.self).sizes == nil)
    }
}

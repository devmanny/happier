import CoreGraphics
import Foundation

/// A size a Mac's display can take, in points: what things measure on it. The fewer, the bigger everything
/// looks from a phone.
public struct RemoteScreenSize: Codable, Hashable, Sendable {
    public var width: Int
    public var height: Int
    /// Drawn with twice the pixels: as big, and sharper.
    public var retina: Bool

    public init(width: Int, height: Int, retina: Bool = false) {
        self.width = width
        self.height = height
        self.retina = retina
    }

    /// The one a display has now.
    public init(_ display: RemoteScreenDisplay) {
        self.init(width: Int(display.width), height: Int(display.height), retina: display.scale > 1)
    }

    /// The same in points: a menu has one entry for the plain and the sharp one.
    public func isAsBig(as other: Self) -> Bool { width == other.width && height == other.height }

    var shape: Double { Double(width) / Double(max(height, 1)) }
}

/// The sizes to choose from for a display, as a menu shows them.
public struct RemoteScreenSizeMenu: Equatable, Sendable {
    /// The one that suits the device watching.
    public let suggested: RemoteScreenSize?
    /// The rest, from the biggest letters to the most room.
    public let others: [RemoteScreenSize]

    /// Under this a Mac's own windows and dialogs don't fit.
    static let least = (width: 1_000, height: 700)

    /// `original`: how the Mac was before anyone changed it, which the menu offers on its own.
    public init(sizes: [RemoteScreenSize], original: RemoteScreenSize, viewport: CGSize) {
        var byShape: [String: RemoteScreenSize] = [:]
        for size in sizes where size.width >= Self.least.width && size.height >= Self.least.height {
            guard size.width != original.width || size.height != original.height else { continue }
            let key = "\(size.width)x\(size.height)"
            if byShape[key]?.retina != true { byShape[key] = size }
        }
        let offered = byShape.values.sorted { ($0.width, $0.height) < ($1.width, $1.height) }
        // Of the ones shaped most like the device, the one nearest its own size. A phone held upright still
        // shows a wide screen.
        let long = max(viewport.width, viewport.height), short = max(min(viewport.width, viewport.height), 1)
        let off = { (size: RemoteScreenSize) in abs(log(size.shape / Double(long / short))) }
        let closest = offered.map(off).min() ?? 0
        let best = offered.filter { off($0) <= closest + 0.03 }.min { abs(Double($0.width) - long) < abs(Double($1.width) - long) }
        suggested = best
        others = offered.filter { $0 != best }
    }
}

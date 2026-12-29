import CoreGraphics
import Foundation

/// Where the Mac's screen is drawn in the viewer, and the mapping between the viewer's points and
/// the shared display (0 to 1 on each axis). The picture is fitted keeping its shape and centered;
/// a local zoom (pinch) enlarges it around a point, and panning moves it without ever showing past
/// its edges.
public struct RemoteScreenGeometry: Equatable, Sendable {
    /// The Mac's display in points (its shape, and how far a scroll goes there).
    public var screenSize: CGSize { didSet { clampPan() } }
    /// The drawing area in the viewer's points. When it changes (the keyboard, a turn of the phone) a zoomed
    /// picture stays as large as it was, with the same part of it in the middle.
    public var viewSize: CGSize {
        didSet {
            let before = Self.fit(screenSize, in: oldValue).width * zoom, fit = fitRect.width
            if isZoomed, before > 0, fit > 0 {
                zoom = min(max(before / fit, 1), Self.maxZoom)
                let change = fit * zoom / before
                pan = CGPoint(x: pan.x * change, y: pan.y * change)
            }
            clampPan()
        }
    }
    public private(set) var zoom: CGFloat = 1
    /// How far the picture is moved from where the zoom alone would put it, in view points.
    public private(set) var pan: CGPoint = .zero

    public static let maxZoom: CGFloat = 8

    public init(screenSize: CGSize, viewSize: CGSize) {
        self.screenSize = screenSize
        self.viewSize = viewSize
    }

    /// The picture at zoom 1: as large as fits, centered.
    public var fitRect: CGRect { Self.fit(screenSize, in: viewSize) }

    private static func fit(_ screenSize: CGSize, in viewSize: CGSize) -> CGRect {
        guard screenSize.width > 0, screenSize.height > 0, viewSize.width > 0, viewSize.height > 0 else {
            return CGRect(origin: .zero, size: viewSize)
        }
        let scale = min(viewSize.width / screenSize.width, viewSize.height / screenSize.height)
        let size = CGSize(width: screenSize.width * scale, height: screenSize.height * scale)
        return CGRect(x: (viewSize.width - size.width) / 2, y: (viewSize.height - size.height) / 2, width: size.width, height: size.height)
    }

    /// Where the picture is drawn now (it may extend past the view when zoomed).
    public var contentRect: CGRect {
        let fit = fitRect
        let size = CGSize(width: fit.width * zoom, height: fit.height * zoom)
        return CGRect(x: (viewSize.width - size.width) / 2 + pan.x, y: (viewSize.height - size.height) / 2 + pan.y,
                      width: size.width, height: size.height)
    }

    public var isZoomed: Bool { zoom > 1.0001 }

    /// The display point under a view point; outside the picture it is clamped to the nearest edge.
    public func normalized(_ point: CGPoint) -> CGPoint {
        let content = contentRect
        guard content.width > 0, content.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: min(max((point.x - content.minX) / content.width, 0), 1),
                       y: min(max((point.y - content.minY) / content.height, 0), 1))
    }

    public func contains(_ point: CGPoint) -> Bool { contentRect.contains(point) }

    public func viewPoint(_ normalized: CGPoint) -> CGPoint {
        let content = contentRect
        return CGPoint(x: content.minX + normalized.x * content.width, y: content.minY + normalized.y * content.height)
    }

    /// A movement in view points as a fraction of the display (the trackpad mode's pointer).
    public func normalizedDelta(_ delta: CGSize) -> CGSize {
        let content = contentRect
        guard content.width > 0, content.height > 0 else { return .zero }
        return CGSize(width: delta.width / content.width, height: delta.height / content.height)
    }

    /// A movement in view points in the Mac's points, so a scroll follows the finger over the picture.
    public func screenDelta(_ delta: CGSize) -> CGSize {
        let content = contentRect
        guard content.width > 0, content.height > 0 else { return .zero }
        return CGSize(width: delta.width * screenSize.width / content.width, height: delta.height * screenSize.height / content.height)
    }

    /// Where a scroll meant for the window in use lands: at the pointer when it's over that window (a list, a
    /// sidebar of it), else in the middle of it. In the Mac's points.
    public static func scrollPoint(pointer: CGPoint, window: CGRect?) -> CGPoint {
        guard let window, !window.isEmpty, !window.contains(pointer) else { return pointer }
        return CGPoint(x: window.midX, y: window.midY)
    }

    /// Zooms by `factor` keeping the display point under `anchor` where it is.
    public mutating func zoom(by factor: CGFloat, around anchor: CGPoint) {
        guard factor.isFinite, factor > 0 else { return }
        let content = contentRect
        guard content.width > 0, content.height > 0 else { return }
        let unit = CGPoint(x: (anchor.x - content.minX) / content.width, y: (anchor.y - content.minY) / content.height)
        zoom = min(max(zoom * factor, 1), Self.maxZoom)
        let fit = fitRect
        let size = CGSize(width: fit.width * zoom, height: fit.height * zoom)
        let origin = CGPoint(x: anchor.x - unit.x * size.width, y: anchor.y - unit.y * size.height)
        pan = CGPoint(x: origin.x - (viewSize.width - size.width) / 2, y: origin.y - (viewSize.height - size.height) / 2)
        clampPan()
    }

    public mutating func pan(by delta: CGSize) {
        pan = CGPoint(x: pan.x + delta.width, y: pan.y + delta.height)
        clampPan()
    }

    public mutating func resetZoom() {
        zoom = 1
        pan = .zero
    }

    /// Moves the picture the least needed for a display point to show inside the view (the pointer
    /// in trackpad mode, when zoomed).
    public mutating func reveal(_ normalized: CGPoint, margin: CGFloat = 24) {
        let point = viewPoint(normalized)
        let inset = min(margin, viewSize.width / 4, viewSize.height / 4)
        var delta = CGSize.zero
        if point.x < inset { delta.width = inset - point.x } else if point.x > viewSize.width - inset { delta.width = viewSize.width - inset - point.x }
        if point.y < inset { delta.height = inset - point.y } else if point.y > viewSize.height - inset { delta.height = viewSize.height - inset - point.y }
        if delta != .zero { pan(by: delta) }
    }

    /// The point in the Mac's global display coordinates (what `CGEvent` takes) for a display point,
    /// kept on that display: 1 maps to its last point, not the first of the next display.
    public static func displayPoint(_ normalized: CGPoint, in bounds: CGRect) -> CGPoint {
        CGPoint(x: min(bounds.minX + (normalized.x * bounds.width).rounded(.down), bounds.maxX - 1),
                y: min(bounds.minY + (normalized.y * bounds.height).rounded(.down), bounds.maxY - 1))
    }

    /// The picture never shows past its edges: centered on an axis where it is smaller than the view.
    private mutating func clampPan() {
        let fit = fitRect
        let size = CGSize(width: fit.width * zoom, height: fit.height * zoom)
        let slackX = max((size.width - viewSize.width) / 2, 0)
        let slackY = max((size.height - viewSize.height) / 2, 0)
        pan = CGPoint(x: min(max(pan.x, -slackX), slackX), y: min(max(pan.y, -slackY), slackY))
    }
}

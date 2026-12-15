import CoreGraphics
import Foundation

/// How touches drive the Mac's pointer (plan §7, Phase 1).
public enum RemoteScreenInputMode: String, CaseIterable, Codable, Sendable {
    /// The finger is the pointer: tap = click where tapped, hold = right click, hold and move = drag,
    /// two fingers = scroll, pinch = local zoom (then one finger pans the picture).
    case touch
    /// The screen is a trackpad: one finger moves the pointer, tap = click where the pointer is,
    /// two fingers = scroll, two-finger tap = right click.
    case trackpad

    /// Touch on the iPad (a big picture to point at), trackpad on the iPhone (too small to hit
    /// a Mac's menus with a finger). A Mac uses its own mouse.
    public static func `default`(for idiom: RemoteScreenIdiom) -> Self {
        idiom == .phone ? .trackpad : .touch
    }
}

/// What the viewer's recognizers report, in view points.
public enum RemoteScreenGesture: Equatable, Sendable {
    /// One finger tapped; `time` in seconds (any monotonic clock) to count double clicks.
    case tap(at: CGPoint, time: TimeInterval)
    case twoFingerTap(at: CGPoint)
    /// A long press was recognized, then moved, then lifted.
    case pressBegan(at: CGPoint)
    case pressMoved(to: CGPoint)
    case pressEnded(at: CGPoint)
    /// One finger dragging (not after a long press): `delta` since the last report.
    case pan(delta: CGSize, at: CGPoint)
    /// Two fingers dragging, or a trackpad or mouse wheel: `delta` since the last report.
    case scroll(delta: CGSize, at: CGPoint)
    /// Pinch: `scale` relative to the last report.
    case pinch(scale: CGFloat, at: CGPoint)
    /// A mouse or trackpad pointer (iPad) moved without buttons, or clicked its secondary button.
    case hover(at: CGPoint)
    case secondaryClick(at: CGPoint)
    /// A mouse or trackpad button held and dragged (iPad): a drag starting right away.
    case dragBegan(at: CGPoint)
    case dragMoved(to: CGPoint)
    case dragEnded(at: CGPoint)
}

/// What goes to the Mac; points from 0 to 1 over the shared display.
public enum RemoteScreenPointerAction: Equatable, Sendable {
    case move(CGPoint)
    case button(RemoteScreenMouseButton, down: Bool, at: CGPoint, clicks: Int)
    /// In the Mac's points; positive `dy` scrolls up.
    case scroll(dx: Double, dy: Double, at: CGPoint)
}

/// Turns gestures into pointer actions for the current mode. Zoom and pan only change the
/// geometry (they are local); everything else becomes actions for the Mac.
public struct RemoteScreenGestureInterpreter: Sendable {
    public var mode: RemoteScreenInputMode
    /// Where the Mac's pointer was last sent (trackpad mode moves it from here).
    public private(set) var cursor = CGPoint(x: 0.5, y: 0.5)

    /// A held finger that moves less than this is still a press (right click), not a drag.
    public static let dragThreshold: CGFloat = 10
    /// Taps closer in time and space than these count as one double (or triple) click.
    public static let multiClickInterval: TimeInterval = 0.4
    public static let multiClickDistance: CGFloat = 24

    private struct Press {
        let start: CGPoint
        let target: CGPoint
        var dragging = false
    }

    private var press: Press?
    private var lastTap: (at: CGPoint, time: TimeInterval, clicks: Int)?

    public init(mode: RemoteScreenInputMode) {
        self.mode = mode
    }

    public mutating func handle(_ gesture: RemoteScreenGesture, geometry: inout RemoteScreenGeometry) -> [RemoteScreenPointerAction] {
        switch gesture {
        case .tap(let point, let time):
            let clicks = countClicks(at: point, time: time)
            if mode == .touch {
                cursor = geometry.normalized(point)
                return [.move(cursor)] + click(.left, clicks: clicks)
            }
            return click(.left, clicks: clicks)

        case .twoFingerTap(let point):
            if mode == .touch { cursor = geometry.normalized(point) }
            return click(.right, clicks: 1)

        case .secondaryClick(let point):
            cursor = geometry.normalized(point)
            return click(.right, clicks: 1)

        case .pressBegan(let point):
            if mode == .touch { cursor = geometry.normalized(point) }
            press = Press(start: point, target: cursor)
            return mode == .touch ? [.move(cursor)] : []

        case .pressMoved(let point):
            guard var current = press else { return [] }
            var actions: [RemoteScreenPointerAction] = []
            if !current.dragging {
                guard hypot(point.x - current.start.x, point.y - current.start.y) >= Self.dragThreshold else { return [] }
                current.dragging = true
                press = current
                actions.append(.button(.left, down: true, at: current.target, clicks: 1))
            }
            cursor = pressPoint(current, at: point, geometry: geometry)
            if mode == .trackpad { geometry.reveal(cursor) }
            actions.append(.move(cursor))
            return actions

        case .pressEnded(let point):
            guard let current = press else { return [] }
            press = nil
            if current.dragging {
                cursor = pressPoint(current, at: point, geometry: geometry)
                return [.button(.left, down: false, at: cursor, clicks: 1)]
            }
            return click(.right, clicks: 1)

        case .pan(let delta, let point):
            if mode == .trackpad {
                let step = geometry.normalizedDelta(delta)
                cursor = clamp(CGPoint(x: cursor.x + step.width, y: cursor.y + step.height))
                geometry.reveal(cursor)
                return [.move(cursor)]
            }
            if geometry.isZoomed {
                geometry.pan(by: delta)
                return []
            }
            cursor = geometry.normalized(point)
            return [.move(cursor)]

        case .scroll(let delta, let point):
            let at = mode == .touch ? geometry.normalized(point) : cursor
            let distance = geometry.screenDelta(delta)
            guard distance != .zero else { return [] }
            return [.scroll(dx: Double(distance.width), dy: Double(distance.height), at: at)]

        case .pinch(let scale, let point):
            geometry.zoom(by: scale, around: point)
            return []

        case .hover(let point):
            cursor = geometry.normalized(point)
            return [.move(cursor)]

        case .dragBegan(let point):
            cursor = geometry.normalized(point)
            press = Press(start: point, target: cursor, dragging: true)
            return [.move(cursor), .button(.left, down: true, at: cursor, clicks: 1)]

        case .dragMoved(let point):
            guard press != nil else { return [] }
            cursor = geometry.normalized(point)
            return [.move(cursor)]

        case .dragEnded(let point):
            guard press != nil else { return [] }
            press = nil
            cursor = geometry.normalized(point)
            return [.button(.left, down: false, at: cursor, clicks: 1)]
        }
    }

    /// Where a held finger points: under it in touch mode; in trackpad mode the pointer moves by
    /// as much as the finger, from where the press began.
    private func pressPoint(_ press: Press, at point: CGPoint, geometry: RemoteScreenGeometry) -> CGPoint {
        guard mode == .trackpad else { return geometry.normalized(point) }
        let step = geometry.normalizedDelta(CGSize(width: point.x - press.start.x, height: point.y - press.start.y))
        return clamp(CGPoint(x: press.target.x + step.width, y: press.target.y + step.height))
    }

    private func click(_ button: RemoteScreenMouseButton, clicks: Int) -> [RemoteScreenPointerAction] {
        [.button(button, down: true, at: cursor, clicks: clicks), .button(button, down: false, at: cursor, clicks: clicks)]
    }

    private mutating func countClicks(at point: CGPoint, time: TimeInterval) -> Int {
        var clicks = 1
        if let last = lastTap, time - last.time <= Self.multiClickInterval, time >= last.time,
           hypot(point.x - last.at.x, point.y - last.at.y) <= Self.multiClickDistance {
            clicks = min(last.clicks + 1, 3)
        }
        lastTap = (point, time, clicks)
        return clicks
    }

    private func clamp(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
    }
}

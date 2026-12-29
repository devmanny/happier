import CoreGraphics
import Foundation

/// How long a Mac's screen stays connected once it's off to one side, and when it asks for Face ID
/// again: going to the chat and back isn't leaving (Manny, Dec 2026). Times are seconds of one clock.
public struct RemoteScreenStay: Equatable, Sendable {
    /// Without being looked at or the app being used.
    public static let limit: TimeInterval = 30

    private var visible = false
    private var lastUse: TimeInterval = 0
    private var left: TimeInterval?
    /// Until the app is away longer than `limit`: in front all the time, it's in the same hands.
    public private(set) var needsUnlock = true

    public init() {}

    /// When to disconnect; nil while someone looks at it.
    public var disconnectsAt: TimeInterval? {
        [visible ? nil : lastUse + Self.limit, left.map { $0 + Self.limit }].compactMap(\.self).min()
    }

    public mutating func unlocked() { needsUnlock = false }

    /// A touch or a key anywhere in the app.
    public mutating func used(at now: TimeInterval) { lastUse = max(lastUse, now) }

    public mutating func setVisible(_ visible: Bool, at now: TimeInterval) {
        self.visible = visible
        used(at: now)
    }

    public mutating func appLeft(at now: TimeInterval) { left = now }

    public mutating func appReturned(at now: TimeInterval) {
        if let left, now - left > Self.limit { needsUnlock = true }
        left = nil
    }
}

/// The conversation and a Mac's screen side by side (iPad), and how the handle between them divides
/// the width.
public enum RemoteScreenSplit {
    public static let minChat: CGFloat = 320, minScreen: CGFloat = 300, handle: CGFloat = 18

    public static func fits(_ width: CGFloat) -> Bool { width >= minChat + handle + minScreen }

    /// `share` of the width for the screen, as far as both keep room to be used.
    public static func screenWidth(share: CGFloat, of width: CGFloat) -> CGFloat {
        min(max(width * share, minScreen), max(width - handle - minChat, minScreen))
    }

    /// The share that leaves the screen this wide.
    public static func share(screenWidth: CGFloat, of width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0.5 }
        return Self.screenWidth(share: screenWidth / width, of: width) / width
    }
}

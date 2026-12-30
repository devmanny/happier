/// The buttons beside a session's title. The title matters most, so the bar holds at most three
/// buttons. When a back button already sits there (the iPhone, a narrow iPad window) it's only ⓘ, and the
/// usage when the conversation or the week is running out; the rest lives in the ⓘ menu, always there.
public enum SessionToolbarLayout {
    public enum Slot: Sendable, Equatable {
        /// Read new messages aloud.
        case readAloud
        /// The usage rings.
        case usage
        /// The ⓘ menu.
        case details
    }

    /// From this much of a limit on, the usage is worth a place beside the title.
    static let runningOut = 0.8

    /// `usage`: how much is used of each limit, from 0 to 1, where known.
    public static func slots(hasBackButton: Bool, usage: [Double?] = []) -> [Slot] {
        guard hasBackButton else { return [.readAloud, .usage, .details] }
        return usage.contains { ($0 ?? 0) >= runningOut } ? [.usage, .details] : [.details]
    }

    /// Whether "read new messages aloud" is in the ⓘ menu, having no room in the bar.
    public static func readAloudInMenu(hasBackButton: Bool) -> Bool {
        !slots(hasBackButton: hasBackButton).contains(.readAloud)
    }

    /// A bar button on the iPhone, the space at each end of the bar, and between two of its islands.
    static let buttonSize = 44.0, margin = 16.0, gap = 12.0

    /// The most the title's island can take of a bar this wide, between the button at its left and the
    /// `trailingButtons` at its right: a bar gives an item all the width it asks for, over its neighbours.
    public static func titleWidth(bar: Double, trailingButtons: Int) -> Double {
        max(0, bar - 2 * margin - 2 * gap - buttonSize * Double(1 + trailingButtons))
    }
}

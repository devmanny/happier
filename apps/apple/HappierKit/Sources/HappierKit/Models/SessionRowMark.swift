import Foundation

/// The one small icon a session's row carries, beside its time and the unread dot. A row used to show up to
/// six, and a pin on every pinned one under a title that already said Pinned (Manny, Dec 2026).
public enum SessionRowMark: Equatable, Sendable {
    /// Its new messages are read aloud here.
    case reading
    /// What's said holding the watch's button goes to it.
    case walkie
    case archived
    case muted

    /// What you turned on yourself comes before what the session is.
    public static func of(reading: Bool, walkie: Bool, archived: Bool, muted: Bool) -> Self? {
        if reading { return .reading }
        if walkie { return .walkie }
        if archived { return .archived }
        return muted ? .muted : nil
    }
}

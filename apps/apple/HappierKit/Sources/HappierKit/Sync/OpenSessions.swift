import Foundation

/// The conversation each window shows, as the window says it: one at a time, and saying it again
/// changes nothing. The same one can be on screen in several windows (Mac, iPad), and it stays
/// open until the last of them shows something else.
struct OpenSessions: Sequence {
    private var shown: [UUID: String] = [:]

    /// The conversation `window` shows now (nil: none). False when that is what it already showed.
    mutating func show(_ id: String?, in window: UUID) -> Bool {
        guard shown[window] != id else { return false }
        shown[window] = id
        return true
    }

    func contains(_ id: String) -> Bool {
        shown.values.contains(id)
    }

    func makeIterator() -> Set<String>.Iterator {
        Set(shown.values).makeIterator()
    }
}

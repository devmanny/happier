import Observation
import os

/// `withObservationTracking` with `onChange` called at most once, as its callers assume.
///
/// Observation usually reports a change once, but not when another reader writes while being told
/// of it: the list of readers still being told keeps this one, and calls it again after the write
/// has already reported it (`KeyedStoreTests`). A reader resuming a continuation then resumes it
/// twice, which closed Happier on the iPhone as a message arrived (iOS 27.3, 9 Dec 2026); one that
/// re-installs itself on change would double with every such write.
public func withObservationTrackingOnce<T>(_ apply: () -> T, onChange: @escaping @Sendable () -> Void) -> T {
    let told = OSAllocatedUnfairLock(initialState: false)
    return withObservationTracking(apply) {
        let first = told.withLock { told in
            defer { told = true }
            return !told
        }
        if first { onChange() }
    }
}

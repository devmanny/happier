import WatchKit

/// Keeps the app running while it reads, also with the wrist down. watchOS freezes an app once the screen
/// dims, and lets audio go on without it only through headphones (the speaker, just from the Series 10 and
/// the Ultra 2 on): on Manny's Ultra a message was cut after a few words. With an extended session
/// (`WKBackgroundModes`) the app stays in front until it's ended here, the crown is pressed or an hour goes by.
@MainActor
final class WatchAwake: NSObject {
    /// It ended without being asked to.
    var onEnd: ((WKExtendedRuntimeSessionInvalidationReason, String?) -> Void)?
    private var session: WKExtendedRuntimeSession?
    private var retrying: Task<Void, Never>?

    /// False when it can't: watchOS only allows it with the app in front.
    func start() -> Bool {
        if session != nil { return true }
        guard WKApplication.shared().applicationState == .active else { return false }
        let session = WKExtendedRuntimeSession()
        session.delegate = self
        self.session = session
        session.start()
        return true
    }

    func end() {
        retrying?.cancel()
        session?.invalidate()
        session = nil
    }

    private func ended(_ id: ObjectIdentifier, _ reason: WKExtendedRuntimeSessionInvalidationReason, _ error: String?) {
        guard let session, ObjectIdentifier(session) == id else { return }
        self.session = nil
        guard reason == .sessionInProgress else { onEnd?(reason, error); return }
        // One message stopped and another touched right away: the session of the first isn't quite gone.
        retrying = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled, !start() { onEnd?(reason, error) }
        }
    }
}

extension WatchAwake: WKExtendedRuntimeSessionDelegate {
    nonisolated func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {}

    nonisolated func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {}

    nonisolated func extendedRuntimeSession(_ extendedRuntimeSession: WKExtendedRuntimeSession,
                                            didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason, error: (any Error)?) {
        let id = ObjectIdentifier(extendedRuntimeSession), error = error.map { ($0 as NSError).code.description }
        Task { @MainActor in ended(id, reason, error) }
    }
}

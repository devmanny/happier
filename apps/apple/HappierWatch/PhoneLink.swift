import HappierKit
import os
import SwiftUI
import WatchConnectivity
import WidgetKit

/// The watch's only source: the iPhone. It keeps the last summary the phone left (saved in the
/// App Group for the complications) and sends the phone what you decide here. No account keys,
/// no relay.
@MainActor
@Observable
final class PhoneLink: NSObject {
    /// One per process: the app and its App Intents share the session with the phone.
    static let shared = PhoneLink()

    private(set) var context: WatchContext? = WatchContext.load()
    /// Sessions acted on from here, until the phone's next summary catches up.
    private(set) var handled: Set<String> = []
    var path: [WatchRoute] = []
    /// Whom the walkie-talkie was just pointed at here, until the phone's summary says the same.
    @ObservationIgnored private var aimedAt: String?

    @ObservationIgnored private let log = Logger(subsystem: "dev.happier.watch", category: "phone")

    private override init() {
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    var attention: [AttentionSnapshot.Item] { (context?.attention.items ?? []).filter { !handled.contains($0.sessionId) } }
    var working: [ActivitySnapshot.Item] { context?.activity.working ?? [] }
    var usage: [ActivitySnapshot.Usage] { context?.activity.usage ?? [] }

    /// Nil until an iPhone app that knows the walkie-talkie leaves a summary.
    var walkie: WalkieContext? { context?.walkie }

    /// Points the walkie-talkie at another conversation, on every device: shown at once, and told to
    /// the phone now or, out of reach, when it's back.
    func aimWalkie(at sessionId: String) {
        guard let context, let walkie = context.walkie, walkie.targetId != sessionId else { return }
        aimedAt = sessionId
        show(WatchContext(attention: context.attention, activity: context.activity, walkie: walkie.aimed(at: sessionId)))
        let message = WatchMessage.walkieTarget(sessionId: sessionId)
        Task {
            // An earlier choice still waiting for the phone would undo this one.
            for transfer in WCSession.default.outstandingUserInfoTransfers {
                if case .walkieTarget = WatchMessage(dictionary: transfer.userInfo) { transfer.cancel() }
            }
            guard case .failed(let reason) = await send(message) else { return heard(sessionId) }
            guard aimedAt == sessionId else { return }
            log.notice("walkie-talkie receiver waits for the phone: \(reason, privacy: .public)")
            if WCSession.default.activationState == .activated { WCSession.default.transferUserInfo(message.dictionary) }
        }
    }

    /// The phone has the choice: from here its summaries decide.
    private func heard(_ sessionId: String) {
        if aimedAt == sessionId { aimedAt = nil }
    }

    func item(_ sessionId: String) -> AttentionSnapshot.Item? {
        context?.attention.items.first { $0.sessionId == sessionId }
    }

    /// Asks the phone; it wakes up to do it even in your pocket. Errors are the phone's words.
    func send(_ message: WatchMessage) async -> WatchReply {
        let session = WCSession.default
        // Activation is asynchronous; an intent may send right after launch.
        for _ in 0..<50 where WCSession.isSupported() && session.activationState != .activated {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard WCSession.isSupported(), session.activationState == .activated else {
            return .failed(String(localized: "Not connected to your iPhone."))
        }
        guard session.isReachable else {
            return .failed(String(localized: "Your iPhone isn't reachable. Keep it nearby and try again."))
        }
        let reply: WatchReply = await withCheckedContinuation { continuation in
            session.sendMessage(message.dictionary, replyHandler: { dictionary in
                continuation.resume(returning: WatchReply(dictionary: dictionary) ?? .failed(String(localized: "Update Happier on your iPhone.")))
            }, errorHandler: { error in
                continuation.resume(returning: .failed(error.localizedDescription))
            })
        }
        if case .done = reply, case .permission(let sessionId, _, _, _) = message { handled.insert(sessionId) }
        if case .done = reply, case .reply(let sessionId, _) = message { handled.insert(sessionId) }
        return reply
    }

    private func receive(_ context: WatchContext) {
        handled = []
        var context = context
        if let aimedAt, let walkie = context.walkie {
            // A summary from before the phone heard of the choice.
            if walkie.targetId == aimedAt || walkie.aimed(at: aimedAt) == walkie { self.aimedAt = nil } else {
                context = WatchContext(attention: context.attention, activity: context.activity, walkie: walkie.aimed(at: aimedAt))
            }
        }
        show(context)
    }

    private func show(_ context: WatchContext) {
        self.context = context
        context.save()
        WidgetCenter.shared.reloadAllTimelines()
    }
}

extension PhoneLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let latest = WatchContext(dictionary: session.receivedApplicationContext)
        Task { @MainActor in
            if let error { log.error("activation failed: \(String(describing: error), privacy: .public)") }
            if let latest, !latest.looksLike(context) { receive(latest) }
            // Oído's pieces that couldn't go before the session was up.
            WatchEar.shared.sendWaiting()
            WatchWalkie.shared.sendWaiting()
        }
    }

    /// One of Oído's pieces reached the iPhone (it leaves the watch) or failed (it stays, and goes
    /// again the next time the app is in front).
    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let failure = error.map { String(describing: $0) }
        if let recording = WalkieRecording(metadata: fileTransfer.file.metadata) {
            Task { @MainActor in WatchWalkie.shared.finished(recording, failure: failure) }
            return
        }
        guard let piece = OidoWatchRecording(metadata: fileTransfer.file.metadata) else { return }
        Task { @MainActor in
            if let failure {
                log.error("oido piece not sent: \(failure, privacy: .public)")
            } else {
                WatchEar.shared.delivered(piece)
            }
        }
    }

    nonisolated func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        guard error == nil, case .walkieTarget(let sessionId) = WatchMessage(dictionary: userInfoTransfer.userInfo) else { return }
        Task { @MainActor in heard(sessionId) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let context = WatchContext(dictionary: applicationContext) else { return }
        Task { @MainActor in receive(context) }
    }
}

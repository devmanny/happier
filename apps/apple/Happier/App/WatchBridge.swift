#if os(iOS)
import HappierKit
import os
import UIKit
import WatchConnectivity

/// The iPhone's side of the Apple Watch: it leaves the watch what's waiting and what's working
/// (the same snapshots as the widgets) and does what the watch asks through the paths the
/// notification buttons and the new-session screen already use. The watch keeps no account keys.
@MainActor
final class WatchBridge: NSObject {
    static let shared = WatchBridge()
    /// Set by the app delegate; nil until then (a message arriving first is refused, not lost: the
    /// watch shows the failure and the user taps again).
    var store: HappierStore?
    /// Set with the store; chunks what Oído on the watch recorded.
    var oido: OidoController?

    private let log = Logger(subsystem: "dev.happier.apple", category: "watch")
    private var lastSent: WatchContext?

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Leaves the watch the latest summary when it changed; the watch gets it when it's next awake.
    func publish(_ context: WatchContext) {
        lastSent = context
        send(context)
    }

    /// The walkie-talkie's receiver, at once: whoever just changed it is about to talk to it. The
    /// rest stays as it was last left.
    func publish(_ walkie: WalkieContext) {
        guard let last = lastSent ?? WatchContext.load() else { return }
        publish(WatchContext(attention: last.attention, activity: last.activity, walkie: walkie))
    }

    private func send(_ context: WatchContext) {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        do {
            try session.updateApplicationContext(context.dictionary)
        } catch {
            log.error("watch context failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func handle(_ message: WatchMessage) async -> WatchReply {
        guard let store else { return .failed(String(localized: "Open Happier on your iPhone first.")) }
        // Woken for this: the work stays alive past the few seconds the system grants by default.
        let task = UIApplication.shared.beginBackgroundTask(withName: "watch-message")
        defer {
            if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
            if UIApplication.shared.applicationState == .background { store.appDidEnterBackground() }
        }
        switch message {
        case .permission, .reply:
            guard let tap = message.pushTap else { return .failed("") }
            return await store.handle(tap) ? .done(sessionId: tap.sessionId) : .failed(store.reachesRelay ? String(localized: "Couldn't reach the agent.") : store.notConnectedMessage)
        case .newSession(let text):
            let reply = await QuickSessionStart.start(text, store: store)
            // Whoever starts it on the watch goes on talking to it: its card comes up there by itself.
            if case .done(let sessionId?) = reply { await store.setWalkieSession(sessionId) }
            return reply
        case .words(let sessionId, let recordings):
            guard var words = await store.walkieWords(sessionId, confirming: recordings) else { return .failed(store.reachesRelay ? String(localized: "Couldn't read that conversation.") : store.notConnectedMessage) }
            words.languages = MessageSpeaker.readingLanguages
            words.rate = MessageSpeaker.shared.rate
            return .words(words)
        case .trace(let events):
            let report: JSONValue = ["kind": "watchWentQuiet", "events": .array(events.map(JSONValue.string))]
            if let data = try? JSONEncoder().encode(report) {
                store.restore()
                await store.saveDeviceDiagnostic(data, kind: .diagnostic, origin: MetricKitReports.origin())
            }
            return .done(sessionId: nil)
        case .olderWords(let sessionId, let seq):
            guard let words = await store.olderWalkieWords(sessionId, before: seq) else { return .failed(String(localized: "Couldn't read that conversation.")) }
            return .words(words)
        case .walkieTarget(let sessionId):
            return await store.setWalkieSession(sessionId) ? .done(sessionId: sessionId) : .failed(store.accountSettingsError ?? store.notConnectedMessage)
        }
    }
}

extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            if let error { log.error("watch activation failed: \(String(describing: error), privacy: .public)") }
            if let lastSent { send(lastSent) }
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// Another watch was paired: start over with it.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in if let lastSent { send(lastSent) } }
    }

    /// A finished piece of what Oído on the watch heard, or something said with the walkie-talkie: kept here before returning (the system
    /// deletes the file then), and chunked by Oído on this phone. A piece kept before Oído was set
    /// up is chunked at its `resume()`.
    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard OidoController.keepWatchRecording(file.fileURL, metadata: file.metadata) else { return }
        Task { @MainActor in oido?.takeWatchRecordings() }
    }

    /// What the watch asked while this phone was out of reach: nobody waits for the answer.
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let decoded = WatchMessage(dictionary: userInfo) else { return }
        Task { @MainActor in _ = await handle(decoded) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        // Decoded here so only a Sendable value crosses to the main actor; the reply closure
        // itself isn't Sendable but is only ever called once, from the task below.
        let decoded = WatchMessage(dictionary: message)
        nonisolated(unsafe) let reply = replyHandler
        Task { @MainActor in
            guard let decoded else {
                reply(WatchReply.failed(String(localized: "Update Happier on your iPhone.")).dictionary)
                return
            }
            reply(await handle(decoded).dictionary)
        }
    }
}
#endif

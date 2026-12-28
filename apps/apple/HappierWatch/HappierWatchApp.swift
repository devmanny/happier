import HappierKit
import SwiftUI
import UserNotifications
import WatchKit

/// One screen: the walkie-talkie's cards, with Oído's ear in the corner. Approving and writing are for
/// the iPhone and its notifications (Manny never did it in this app, Dec 2026).
@main
struct HappierWatchApp: App {
    @WKApplicationDelegateAdaptor private var delegate: WatchAppDelegate
    @State private var phone = PhoneLink.shared
    @State private var cards = WatchCards.shared
    @State private var ear = WatchEar.shared
    @State private var walkie = WatchWalkie.shared
    @State private var voice = WatchVoice.shared
    /// The Push to Talk complication was tapped; watchOS only lets a recording start once the app is in front.
    @State private var talkWhenActive = false
    /// It was closed or in the background, not just covered for a moment.
    @State private var wasAway = true
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            NavigationStack { WalkieView() }
                .environment(phone)
                .environment(cards)
                .environment(ear)
                .environment(walkie)
                .environment(voice)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    voice.note("phase \(phase)\(cards.isDimmed ? ", dimmed" : "")")
                    if phase == .background {
                        wasAway = true
                        cards.appLeftTheScreen()
                    }
                    guard phase == .active else { return }
                    if wasAway { cards.appBecameActive() }
                    wasAway = false
                    ear.appBecameActive()
                    voice.appBecameActive()
                    walkie.sendWaiting()
                    startTalking()
                }
                .onOpenURL { url in
                    guard url.scheme == "happier-watch", url.host == "talk" else { return }
                    talkWhenActive = true
                    if scenePhase == .active { startTalking() }
                }
        }
    }

    private func startTalking() {
        guard talkWhenActive else { return }
        talkWhenActive = false
        guard !walkie.isTalking, phone.walkie?.hasComputer == true else { return }
        walkie.toggle(for: cards.receiverForTalking())
    }
}

/// Notifications the iPhone passes on: touching one opens its conversation here and reads it aloud.
final class WatchAppDelegate: NSObject, WKApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching() {
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let tap = Self.tap(response.notification, action: response.actionIdentifier, reply: (response as? UNTextInputNotificationResponse)?.userText)
        completionHandler()
        guard let tap, let sessionId = tap.sessionId else { return }
        Task { @MainActor in
            // Allow, Deny and Reply are the iPhone's; if one lands here, it's passed on.
            if let permission = tap.permission {
                _ = await PhoneLink.shared.send(.permission(sessionId: sessionId, requestId: permission.requestId, tool: permission.tool, allow: permission.allow))
            } else if let reply = tap.reply {
                _ = await PhoneLink.shared.send(.reply(sessionId: sessionId, text: reply))
            } else {
                WatchCards.shared.open(sessionId)
            }
        }
    }

    /// With the app in front: the card on screen just gets its new message; the others show as usual.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let sessionId = Self.tap(notification, action: PushNotifications.defaultAction, reply: nil)?.sessionId
        nonisolated(unsafe) let answer = completionHandler
        Task { @MainActor in
            // Not on top of you while you talk: it's in Notification Center.
            guard !WatchWalkie.shared.isBusy else { return answer([.list]) }
            guard let sessionId, sessionId == WatchCards.shared.selectedId else { return answer([.banner, .sound]) }
            answer([])
            await WatchCards.shared.refresh(sessionId)
        }
    }

    nonisolated private static func tap(_ notification: UNNotification, action: String, reply: String?) -> PushTap? {
        guard let data = try? JSONSerialization.data(withJSONObject: notification.request.content.userInfo),
              let userInfo = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return PushNotifications.tap(userInfo: userInfo, action: action, replyText: reply)
    }
}

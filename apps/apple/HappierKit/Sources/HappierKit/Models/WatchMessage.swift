import Foundation

/// What the Apple Watch asks the iPhone to do, as a WatchConnectivity message. The watch has no
/// account keys and never talks to the relay: the phone does each of these through the same
/// paths a notification's buttons use (`HappierStore.handle(PushTap)`) or the new-session screen
/// (`createSession`).
public enum WatchMessage: Equatable, Sendable {
    case permission(sessionId: String, requestId: String, tool: String, allow: Bool)
    case reply(sessionId: String, text: String)
    case newSession(text: String)
    /// Whom the walkie-talkie talks to from now on (`AccountSettings.walkieSessionId`).
    case walkieTarget(sessionId: String)
    /// What was said lately in a conversation (`WatchReply.words`), and whether what was said to it on
    /// the watch (`WalkieRecording.id`) is already there.
    case words(sessionId: String, confirming: [String])
    /// What was said before that (`WalkieWords.olderFrom`).
    case olderWords(sessionId: String, before: Int)
    /// What happened while the watch read aloud and went quiet, for a report; never what it read.
    case trace([String])

    /// Property-list form for `WCSession.sendMessage`.
    public var dictionary: [String: Any] {
        switch self {
        case .permission(let sessionId, let requestId, let tool, let allow):
            ["action": "permission", "sessionId": sessionId, "requestId": requestId, "tool": tool, "allow": allow]
        case .reply(let sessionId, let text):
            ["action": "reply", "sessionId": sessionId, "text": text]
        case .newSession(let text):
            ["action": "newSession", "text": text]
        case .walkieTarget(let sessionId):
            ["action": "walkieTarget", "sessionId": sessionId]
        case .words(let sessionId, let recordings):
            ["action": "words", "sessionId": sessionId, "confirming": recordings]
        case .olderWords(let sessionId, let seq):
            ["action": "olderWords", "sessionId": sessionId, "before": seq]
        case .trace(let events):
            ["action": "trace", "events": events]
        }
    }

    public init?(dictionary: [String: Any]) {
        func text(_ key: String) -> String? {
            guard let value = (dictionary[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        switch dictionary["action"] as? String {
        case "permission":
            guard let sessionId = text("sessionId"), let requestId = text("requestId"), let allow = dictionary["allow"] as? Bool else { return nil }
            self = .permission(sessionId: sessionId, requestId: requestId, tool: dictionary["tool"] as? String ?? "", allow: allow)
        case "reply":
            guard let sessionId = text("sessionId"), let text = text("text") else { return nil }
            self = .reply(sessionId: sessionId, text: text)
        case "newSession":
            guard let text = text("text") else { return nil }
            self = .newSession(text: text)
        case "walkieTarget":
            guard let sessionId = text("sessionId") else { return nil }
            self = .walkieTarget(sessionId: sessionId)
        case "trace":
            guard let events = dictionary["events"] as? [String], !events.isEmpty else { return nil }
            self = .trace(events)
        case "olderWords":
            guard let sessionId = text("sessionId"), let seq = dictionary["before"] as? Int else { return nil }
            self = .olderWords(sessionId: sessionId, before: seq)
        case "words":
            guard let sessionId = text("sessionId") else { return nil }
            self = .words(sessionId: sessionId, confirming: dictionary["confirming"] as? [String] ?? [])
        default:
            return nil
        }
    }

    /// The notification tap this amounts to (nil for what has its own path).
    public var pushTap: PushTap? {
        switch self {
        case .permission(let sessionId, let requestId, let tool, let allow):
            PushTap(sessionId: sessionId, permission: .init(allow: allow, requestId: requestId, tool: tool))
        case .reply(let sessionId, let text):
            PushTap(sessionId: sessionId, permission: nil, reply: text)
        case .newSession, .walkieTarget, .words, .olderWords, .trace:
            nil
        }
    }
}

/// The iPhone's answer to a `WatchMessage`.
public enum WatchReply: Equatable, Sendable {
    /// Done; the session it concerned (the new one, for a new session).
    case done(sessionId: String?)
    case words(WalkieWords)
    case failed(String)

    public var dictionary: [String: Any] {
        switch self {
        case .done(let sessionId):
            var reply: [String: Any] = ["ok": true]
            if let sessionId { reply["sessionId"] = sessionId }
            return reply
        case .words(let words):
            return ["ok": true, "words": (try? JSONEncoder().encode(words)) ?? Data()]
        case .failed(let message):
            return ["ok": false, "error": message]
        }
    }

    public init?(dictionary: [String: Any]) {
        guard let ok = dictionary["ok"] as? Bool else { return nil }
        if ok, let data = dictionary["words"] as? Data {
            guard let words = try? JSONDecoder().decode(WalkieWords.self, from: data) else { return nil }
            self = .words(words)
            return
        }
        self = ok ? .done(sessionId: dictionary["sessionId"] as? String) : .failed(dictionary["error"] as? String ?? "")
    }
}

/// What the iPhone leaves the watch (`WCSession.updateApplicationContext`): the same two snapshots
/// the Home Screen widgets show. The watch app saves them in its own App Group for its complications.
public struct WatchContext: Equatable, Sendable {
    public let attention: AttentionSnapshot
    public let activity: ActivitySnapshot
    /// Nil from an iPhone app older than the walkie-talkie.
    public let walkie: WalkieContext?

    public init(attention: AttentionSnapshot, activity: ActivitySnapshot, walkie: WalkieContext? = nil) {
        self.attention = attention
        self.activity = activity
        self.walkie = walkie
    }

    public var dictionary: [String: Any] {
        var context: [String: Any] = ["v": 1]
        if let data = try? JSONEncoder().encode(attention) { context["attention"] = data }
        if let data = try? JSONEncoder().encode(activity) { context["activity"] = data }
        if let walkie, let data = try? JSONEncoder().encode(walkie) { context["walkie"] = data }
        return context
    }

    public init?(dictionary: [String: Any]) {
        guard let attentionData = dictionary["attention"] as? Data, let activityData = dictionary["activity"] as? Data,
              let attention = try? JSONDecoder().decode(AttentionSnapshot.self, from: attentionData),
              let activity = try? JSONDecoder().decode(ActivitySnapshot.self, from: activityData) else { return nil }
        self.attention = attention
        self.activity = activity
        walkie = (dictionary["walkie"] as? Data).flatMap { try? JSONDecoder().decode(WalkieContext.self, from: $0) }
    }

    public static func load(from defaults: UserDefaults? = UserDefaults(suiteName: AttentionSnapshot.appGroup)) -> WatchContext? {
        guard let attention = AttentionSnapshot.load(from: defaults), let activity = ActivitySnapshot.load(from: defaults) else { return nil }
        return WatchContext(attention: attention, activity: activity, walkie: WalkieContext.load(from: defaults))
    }

    public func save(to defaults: UserDefaults? = UserDefaults(suiteName: AttentionSnapshot.appGroup)) {
        attention.save(to: defaults)
        activity.save(to: defaults)
        walkie?.save(to: defaults)
    }

    /// Whether showing `other` instead would change anything on the watch.
    public func looksLike(_ other: WatchContext?) -> Bool {
        guard let other else { return false }
        return attention.looksLike(other.attention) && activity.looksLike(other.activity) && walkie == other.walkie
    }
}

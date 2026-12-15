import Foundation

extension Session {
    /// What this session waits on you for: its first pending request (an approval, a question, a
    /// plan), else what it said that you haven't read. The widgets, the watch and the inbox go by it.
    public enum Waiting: Equatable, Sendable {
        case request(PendingRequest)
        case unread(since: Date)
    }

    public var waiting: Waiting? {
        if let first = Transcript.pendingRequests(from: agentState).first { return .request(first) }
        return unreadSince.map { .unread(since: $0) }
    }
}

/// The inbox's cards: each time a session waited on you, with the agent's last words, and how it
/// was answered. A card stays after it's handled until you swipe it away, so one answered by
/// mistake can still be found, with its session (Manny's ask, Dec 2026). Kept on this device.
public struct Inbox: Codable, Equatable, Sendable {
    public enum Wait: Codable, Equatable, Sendable {
        /// A tool it wants to run ("Bash: git push").
        case permission(requestId: String, tool: String, summary: String)
        /// A question or a plan, answered in the conversation.
        case question(requestId: String, tool: String, summary: String)
        /// It finished, with something you haven't read.
        case reply
    }

    public enum Answer: Codable, Equatable, Sendable {
        case allowed
        case denied
        case replied(String)
        /// Answered or read somewhere else (the conversation, a notification, another device), or
        /// the agent went on without it.
        case elsewhere
    }

    public struct Card: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public let sessionId: String
        public var title: String
        public var agentId: String?
        public let wait: Wait
        /// When it started waiting.
        public let since: Date
        /// The agent's last words when it stopped, once read.
        public var words: String?
        public var answer: Answer?
        public var answeredAt: Date?

        public var isPending: Bool { answer == nil }

        /// Allow or Deny, as a notification's buttons send them.
        public func permissionTap(allow: Bool) -> PushTap? {
            guard case .permission(let requestId, let tool, _) = wait else { return nil }
            return PushTap(sessionId: sessionId, permission: .init(allow: allow, requestId: requestId, tool: tool))
        }

        /// Text sent to the session without opening it, as a notification's Reply sends it.
        public func replyTap(_ text: String) -> PushTap {
            PushTap(sessionId: sessionId, permission: nil, reply: text)
        }

        /// Opens its session.
        public var openTap: PushTap { PushTap(sessionId: sessionId, permission: nil) }
    }

    /// Waiting first (requests before replies), newest first; then the handled ones, latest first.
    public private(set) var cards: [Card] = []

    public init() {}

    public var pending: [Card] { cards.filter(\.isPending) }
    public var handled: [Card] { cards.filter { !$0.isPending } }

    /// The sessions waiting on you, for the cards and the bell's dot. A sub-session waits on the
    /// session it's listed under, which answers it, so it's left out (Manny's ask, Dec 2026); once
    /// that session is archived, it waits on you.
    public static func waitingOnYou(_ sessions: some Collection<Session>) -> [Session] {
        let listed = Set(sessions.lazy.filter(\.isUserFacing).map(\.id))
        return sessions.filter { $0.isUserFacing && $0.waiting != nil && !Self.isSubSession($0, listed: listed) }
    }

    private static func isSubSession(_ session: Session, listed: Set<String>) -> Bool {
        session.parentSessionId.map { $0 != session.id && listed.contains($0) } ?? false
    }

    /// Brings the cards up to what the sessions wait on now: a new wait is a new card, and a
    /// card whose wait ended without an answer from it is kept as handled elsewhere. A
    /// sub-session's cards, from before they were left out, go.
    public mutating func update(sessions: [Session], now: Date = .now) {
        let listed = Set(sessions.lazy.filter(\.isUserFacing).map(\.id))
        let subSessions = Set(sessions.lazy.filter { Self.isSubSession($0, listed: listed) }.map(\.id))
        cards.removeAll { subSessions.contains($0.sessionId) }
        var current: Set<String> = []
        for session in Self.waitingOnYou(sessions) {
            guard let waiting = session.waiting else { continue }
            let card = Self.card(for: session, waiting: waiting)
            current.insert(card.id)
            if let index = cards.firstIndex(where: { $0.id == card.id }) {
                if cards[index].isPending {
                    cards[index].title = card.title
                    cards[index].agentId = card.agentId
                }
            } else {
                cards.append(card)
            }
        }
        for index in cards.indices where cards[index].isPending && !current.contains(cards[index].id) {
            cards[index].answer = .elsewhere
            cards[index].answeredAt = now
        }
        sort()
    }

    /// Answered from the card. It may already show as handled elsewhere: the session's change can
    /// arrive before the answer's reply.
    public mutating func answer(_ id: String, with answer: Answer, at date: Date = .now) {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[index].answer = answer
        cards[index].answeredAt = date
        sort()
    }

    public mutating func setWords(_ words: String, for id: String) {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[index].words = words
    }

    public mutating func remove(_ id: String) {
        cards.removeAll { $0.id == id }
    }

    public mutating func removeHandled() {
        cards.removeAll { !$0.isPending }
    }

    private static func card(for session: Session, waiting: Session.Waiting) -> Card {
        let wait: Wait
        let id: String
        let since: Date
        switch waiting {
        case .request(let request):
            wait = request.kind == .userAction
                ? .question(requestId: request.id, tool: request.tool, summary: request.summary)
                : .permission(requestId: request.id, tool: request.tool, summary: request.summary)
            id = "\(session.id)/\(request.id)"
            since = request.createdAt ?? session.updatedAt
        case .unread(let unread):
            wait = .reply
            // Unread since the same moment until it's read: one card for that stretch.
            id = "\(session.id)/unread/\(Int(unread.timeIntervalSince1970 * 1000))"
            since = max(unread, session.updatedAt)
        }
        return Card(id: id, sessionId: session.id, title: session.title, agentId: session.agentId, wait: wait, since: since)
    }

    private mutating func sort() {
        cards.sort { a, b in
            if a.isPending != b.isPending { return a.isPending }
            if a.isPending {
                let aRequest = a.wait != .reply, bRequest = b.wait != .reply
                if aRequest != bRequest { return aRequest }
                return a.since > b.since
            }
            return (a.answeredAt ?? a.since) > (b.answeredAt ?? b.since)
        }
    }

    // MARK: Kept on this device

    private static let key = "happier.inbox.v1"

    public static func load(from defaults: UserDefaults = .standard) -> Inbox {
        guard let data = defaults.data(forKey: key), let inbox = try? JSONDecoder().decode(Inbox.self, from: data) else { return Inbox() }
        return inbox
    }

    public func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

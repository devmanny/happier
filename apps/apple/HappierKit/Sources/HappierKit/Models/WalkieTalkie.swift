import Foundation

/// What the Apple Watch needs for the walkie-talkie: who receives it now, and whom else it can be
/// pointed at with the crown.
public struct WalkieContext: Codable, Equatable, Sendable {
    public struct Choice: Codable, Equatable, Sendable, Identifiable {
        public let sessionId: String
        public let title: String
        public let agentId: String?
        /// Nil from an iPhone app that didn't tell them apart yet.
        public let pinned: Bool?
        public var id: String { sessionId }

        public init(sessionId: String, title: String, agentId: String?, pinned: Bool? = nil) {
            self.sessionId = sessionId
            self.title = title
            self.agentId = agentId
            self.pinned = pinned
        }
    }

    /// Enough to turn through with the crown.
    public static let maxChoices = 15
    private static let key = "happier.walkie.v1"

    public let targetId: String?
    /// The pinned conversations, then the most recent ones, without those another one started, and the
    /// receiver wherever it is in the list.
    public let choices: [Choice]
    /// Whether the iPhone knows which computer transcribes (Oído's).
    public let hasComputer: Bool

    public var target: Choice? { choices.first { $0.sessionId == targetId } }

    /// `sessions` in the order the app lists them, by `date`; the pinned ones go as its Pinned section
    /// has them. A receiver that was archived or deleted is none.
    public init(targetId: String?, sessions: [Session], pinned: [String] = [], date: (Session) -> Date = \.sortDate, hasComputer: Bool) {
        let here = sessions.filter { $0.archivedAt == nil }
        let ids = Set(here.map(\.id))
        // Those another one here started answer to it, not to you; the one you chose is always there.
        let heads = here.filter { $0.id == targetId || $0.parentSessionId.map(ids.contains) != true }
        let listed = SessionSidebar.groups(here, pinned: pinned, date: date).pinned.map(\.id)
        let open = SessionPins.pinnedFirst(heads, pinned: listed, id: \.id)
        let onTop = Set(listed)
        let target = open.first { $0.id == targetId }
        var chosen = Array(open.prefix(Self.maxChoices))
        if let target, !chosen.contains(where: { $0.id == target.id }) { chosen[chosen.count - 1] = target }
        self.targetId = target?.id
        choices = chosen.map { Choice(sessionId: $0.id, title: $0.title, agentId: $0.agentId, pinned: onTop.contains($0.id)) }
        self.hasComputer = hasComputer
    }

    /// The cards in the order they're on screen: the ones there keep their place while you look at
    /// them, with new ones after them, and the pinned ones are always on top. `previous` empty starts
    /// over, in the order of the list.
    public static func arranged(_ choices: [Choice], after previous: [Choice]) -> [Choice] {
        let byId = Dictionary(choices.map { ($0.sessionId, $0) }, uniquingKeysWith: { first, _ in first })
        let shown = Set(previous.map(\.sessionId))
        let all = previous.compactMap { byId[$0.sessionId] } + choices.filter { !shown.contains($0.sessionId) }
        return all.filter { $0.pinned == true } + all.filter { $0.pinned != true }
    }

    /// Signed out: nobody to talk to.
    public static let none = WalkieContext(targetId: nil, sessions: [], hasComputer: false)

    /// What to leave the watch now: `saved`, the last one, stands in for what isn't loaded yet
    /// (`settings` or `pinned` nil, or no sessions right after launch), so a launch doesn't undo the
    /// receiver nor the pins.
    public static func current(settings: AccountSettings?, sessions: [Session], pinned: [String]? = [], date: (Session) -> Date = \.sortDate,
                               loaded: Bool, hasComputer: Bool, saved: WalkieContext?) -> WalkieContext? {
        guard loaded else { return saved }
        let pinned = pinned ?? saved?.choices.filter { $0.pinned == true }.map(\.sessionId) ?? []
        return WalkieContext(targetId: settings.map(\.walkieSessionId) ?? saved?.targetId, sessions: sessions, pinned: pinned, date: date, hasComputer: hasComputer)
    }

    private init(targetId: String?, choices: [Choice], hasComputer: Bool) {
        self.targetId = targetId
        self.choices = choices
        self.hasComputer = hasComputer
    }

    /// Picked on the watch, before the iPhone confirms it. Unchanged for a conversation it can't pick.
    public func aimed(at sessionId: String) -> WalkieContext {
        guard choices.contains(where: { $0.sessionId == sessionId }) else { return self }
        return WalkieContext(targetId: sessionId, choices: choices, hasComputer: hasComputer)
    }

    public static func load(from defaults: UserDefaults? = UserDefaults(suiteName: AttentionSnapshot.appGroup)) -> WalkieContext? {
        defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode(WalkieContext.self, from: $0) }
    }

    public func save(to defaults: UserDefaults? = UserDefaults(suiteName: AttentionSnapshot.appGroup)) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults?.set(data, forKey: Self.key)
    }
}

/// The crown over the cards. The system counts turning it up as more, and up is back towards the first
/// card, as a list scrolls: so the first one is the most, and the rest go down from there.
public enum WalkieCrown {
    public static func turn(of index: Int) -> Double { -Double(index) }
    public static func index(at turn: Double) -> Int { -Int(turn.rounded()) }
    public static func range(count: Int) -> ClosedRange<Double> { -Double(max(count - 1, 1))...0 }
}

/// What was said lately in a conversation, for its card on the watch: the iPhone sends it when asked.
public struct WalkieWords: Codable, Equatable, Sendable {
    public struct Line: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public let text: String
        /// Yours rather than the agent's.
        public let mine: Bool
        /// Its place in the conversation; nil while it waits for the agent.
        public let seq: Int?

        public init(id: String, text: String, mine: Bool, seq: Int? = nil) {
            self.id = id
            self.text = text
            self.mine = mine
            self.seq = seq
        }
    }

    private static let maxLines = 12
    private static let maxCharacters = 4_000
    /// A message to the watch can carry 65 KB.
    private static let maxBytes = 48_000
    /// Shorter than this, after something longer, is an aside ("nothing else found").
    private static let asideCharacters = 160

    /// Oldest first.
    public let lines: [Line]
    public let working: Bool
    /// How this iPhone reads aloud (Settings › Read Aloud), so the watch does the same.
    public var languages: [String]?
    public var rate: Double?
    /// Of the recordings the watch asked about, the ones whose message is already there.
    public var arrived: [String]?
    /// Where to go on from for what's before these (`WatchMessage.olderWords`); nil at the beginning.
    public var olderFrom: Int?

    /// `items` oldest first, as the conversation has them; `queued`, yours still waiting for the agent.
    public init(items: [ChatItem], queued: [Line] = [], working: Bool) {
        var lines: [Line] = queued.suffix(3).reversed().map { Line(id: $0.id, text: Self.trimmed($0.text), mine: $0.mine) }
        var bytes = lines.reduce(0) { $0 + $1.text.utf8.count }
        for item in items.reversed() {
            guard lines.count < Self.maxLines else { break }
            let line: Line
            switch item {
            case .agentText(let said) where !said.isThinking: line = Line(id: said.id, text: Self.trimmed(said.text), mine: false, seq: said.seq)
            // Another conversation's message isn't yours.
            case .userText(let said) where said.sessionMessageOrigin == nil: line = Line(id: said.id, text: Self.trimmed(said.text), mine: true, seq: said.seq)
            default: continue
            }
            guard !line.text.isEmpty else { continue }
            bytes += line.text.utf8.count
            guard bytes <= Self.maxBytes || lines.isEmpty else { break }
            lines.append(line)
        }
        self.lines = lines.reversed()
        self.working = working
        olderFrom = lines.last(where: { $0.seq != nil })?.seq
    }

    private static func trimmed(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count <= maxCharacters ? text : text.prefix(maxCharacters) + "…"
    }

    /// What the agent answered last, since your last message if it has: the last thing it said, or
    /// the longer one before it when what came after were only asides. What's only for the record
    /// counts when there's nothing else.
    public var main: Line? {
        let heard = lines.filter { $0.mine || !FYIMark.isOn($0.text) }
        let turns = (heard.contains { !$0.mine } ? heard : lines).split(whereSeparator: \.mine)
        guard let last = turns.last?.last else { return nil }
        guard last.text.count < Self.asideCharacters else { return last }
        return turns.last?.last { $0.text.count >= Self.asideCharacters } ?? last
    }

    /// Your last message there.
    public var asked: Line? { lines.last { $0.mine } }

    /// Whether `main` is what it answered to `asked`, and not what it had said before.
    public var isAnswered: Bool {
        guard let asked = lines.lastIndex(where: \.mine) else { return true }
        guard let main, let answer = lines.firstIndex(of: main) else { return false }
        return answer > asked
    }

    /// Where the card opens: what you asked with its answer below, or the answer itself when it said
    /// other things first.
    public var anchorId: String? {
        guard let asked = lines.lastIndex(where: \.mine) else { return main?.id }
        guard isAnswered, let main, let answer = lines.firstIndex(of: main), answer > asked + 1 else { return lines[asked].id }
        return main.id
    }

    /// The conversation on the card, with what the finger has loaded, brought up to date.
    public static func thread(_ thread: [Line], updatedWith latest: [Line]) -> [Line] {
        guard let first = latest.first?.seq, thread.contains(where: { line in latest.contains { $0.id == line.id } }) else { return latest }
        return thread.filter { ($0.seq ?? .max) < first } + latest
    }

    public static func thread(_ thread: [Line], withOlder older: [Line]) -> [Line] {
        older.filter { line in !thread.contains { $0.id == line.id } } + thread
    }

    /// The line `id` and what the agent said after it, to read in a row (`ReadAloudQueue.recap`).
    public static func recap(of thread: [Line], from id: String) -> [Line] {
        thread.drop { $0.id != id }.filter { !$0.mine && ($0.id == id || !FYIMark.isOn($0.text)) }
    }

    /// How many things it said after `main`.
    public var laterThanMain: Int {
        guard let main, let index = lines.firstIndex(of: main) else { return 0 }
        return lines[(index + 1)...].count { !$0.mine }
    }
}

/// What the watch reads aloud by itself, in order: each thing the agent says as it arrives while you
/// follow its conversation, and what it answered to you even if you looked away meanwhile.
public struct WalkieHeard: Equatable, Sendable {
    /// What was already there or has been read, by id and by text (a message can change id once stored).
    private var seen: [String: Set<String>] = [:]
    /// Conversations you talked to and owe you an answer.
    private var waiting: Set<String> = []
    /// Texts still growing when last seen.
    private var growing: [String: String] = [:]

    public init() {}

    /// The app was opened: what's already there isn't news, except where you're owed an answer.
    public mutating func startOver() { seen = seen.filter { waiting.contains($0.key) } }

    /// The app was closed by hand: nothing is owed aloud any more.
    public mutating func closed() { self = WalkieHeard() }

    public mutating func sent(to sessionId: String, words: WalkieWords?) {
        waiting.insert(sessionId)
        if seen[sessionId] == nil { seen[sessionId] = Self.marks(words?.lines ?? []) }
    }

    public func isWaiting(in sessionId: String) -> Bool { waiting.contains(sessionId) }

    private static func marks(_ lines: [WalkieWords.Line]) -> Set<String> {
        Set(lines.filter { !$0.mine }.flatMap { [$0.id, $0.text] })
    }

    /// What to read now, oldest first.
    public mutating func arrived(_ words: WalkieWords, in sessionId: String) -> [WalkieWords.Line] {
        guard let before = seen[sessionId] else {
            seen[sessionId] = Self.marks(words.lines)
            return []
        }
        var fresh = words.lines.filter { !$0.mine && !before.contains($0.id) && !before.contains($0.text) && !FYIMark.isOn($0.text) }
        // The last thing said may still be coming: once it's the same twice, or the agent is done.
        if words.working, let last = fresh.last, last == words.lines.last, growing[sessionId] != last.text {
            growing[sessionId] = last.text
            fresh.removeLast()
        } else {
            growing[sessionId] = nil
        }
        seen[sessionId] = before.union(Self.marks(fresh))
        if !words.working, !fresh.isEmpty { waiting.remove(sessionId) }
        return fresh
    }
}

/// One thing said with the walkie-talkie, on its way from the watch to the iPhone
/// (`WCSession.transferFile`) and from there to the computer that transcribes it. It carries the
/// conversation the watch showed when it was said, so changing the receiver afterwards doesn't
/// reroute it. As with `OidoWatchRecording`, the file's name says everything about it.
public struct WalkieRecording: Equatable, Sendable {
    private static let metadataKey = "walkieRecording"
    private static let prefix = "walkie"

    public let id: String
    public let sessionId: String
    /// To the millisecond, as the name keeps it.
    public let startedAt: Date

    var startMs: Int64 { Int64((startedAt.timeIntervalSince1970 * 1000).rounded()) }

    /// Nil when `sessionId` couldn't be one: it ends up in a file name and in a command.
    public init?(sessionId: String, startedAt: Date, id: String = UUID().uuidString.lowercased()) {
        guard sessionId.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9_\-]{0,127}/) != nil else { return nil }
        self.id = id
        self.sessionId = sessionId
        self.startedAt = Date(timeIntervalSince1970: (startedAt.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    /// `walkie_<startMs>_<id>_<sessionId>.m4a`.
    public var fileName: String { "\(Self.prefix)_\(startMs)_\(id)_\(sessionId).m4a" }

    /// Only a name this type writes, so nothing that could leave the folder it's saved in.
    public init?(fileName: String) {
        guard fileName.hasSuffix(".m4a") else { return nil }
        // At most three cuts: a session id may have underscores of its own.
        let parts = fileName.dropLast(4).split(separator: "_", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == Self.prefix, let ms = Int64(parts[1]), ms >= 0,
              UUID(uuidString: parts[2]) != nil, parts[2] == parts[2].lowercased() else { return nil }
        self.init(sessionId: parts[3], startedAt: Date(timeIntervalSince1970: Double(ms) / 1000), id: parts[2])
    }

    public var metadata: [String: Any] { [Self.metadataKey: fileName] }

    public init?(metadata: [String: Any]?) {
        guard let name = metadata?[Self.metadataKey] as? String else { return nil }
        self.init(fileName: name)
    }
}

/// The walkie-talkie's button: hold it to talk and let go to send; or tap it to talk hands-free
/// until the next tap, for something long. The Action button can't be held, so it does the latter. A
/// touch the system takes away (a notification on top) isn't letting go: it goes on hands-free. Sliding up
/// to the top of the screen and letting go there cancels.
public struct WalkieButton: Equatable, Sendable {
    public enum Action: Equatable, Sendable { case start, send, cancel }

    /// How much of the screen the finger crosses to cancel: from the button at the bottom to the top part,
    /// too far for one that just moved. Once there, it takes coming well back to undo it.
    static let cancelShare = 0.55
    private static let backShare = 0.4

    /// Let go sooner than this and it was a tap.
    static let tapSeconds = 0.35

    public private(set) var isTalking = false
    public private(set) var isHandsFree = false
    /// Letting go now cancels.
    public private(set) var willCancel = false
    /// How much of the way up the finger is, 0 to 1.
    public private(set) var cancelProgress = 0.0
    private var pressedAt: Double?
    /// The touch taken away, and since when it had been held.
    private var lost: (at: Double, since: Double)?

    /// A touch back this soon is the same finger, which never left.
    static let sameTouchSeconds = 1.0

    public init() {}

    public static func == (a: Self, b: Self) -> Bool {
        a.isTalking == b.isTalking && a.isHandsFree == b.isHandsFree && a.pressedAt == b.pressedAt && a.lost?.at == b.lost?.at
            && a.willCancel == b.willCancel && a.cancelProgress == b.cancelProgress
    }

    /// The finger, held down, is this far above where it started, as a share of the screen's height.
    public mutating func moved(up share: Double) {
        guard isTalking, pressedAt != nil else { return }
        willCancel = share >= (willCancel ? Self.backShare : Self.cancelShare)
        cancelProgress = willCancel ? 1 : max(0, min(share / Self.cancelShare, 1))
    }

    public mutating func touchLost(at time: Double) {
        guard isTalking, let pressedAt else { return }
        lost = (time, pressedAt)
        self.pressedAt = nil
        isHandsFree = true
        willCancel = false
        cancelProgress = 0
    }

    public mutating func pressed(at time: Double) -> Action? {
        guard !isTalking else {
            if let lost, time - lost.at < Self.sameTouchSeconds {
                pressedAt = lost.since
                self.lost = nil
                isHandsFree = false
                return nil
            }
            reset()
            return .send
        }
        isTalking = true
        pressedAt = time
        return .start
    }

    public mutating func released(at time: Double) -> Action? {
        guard let pressedAt else { return nil }
        self.pressedAt = nil
        guard !willCancel else {
            reset()
            return .cancel
        }
        guard time - pressedAt >= Self.tapSeconds else {
            isHandsFree = true
            return nil
        }
        reset()
        return .send
    }

    public mutating func toggled() -> Action {
        let action: Action = isTalking ? .send : .start
        reset()
        isTalking = action == .start
        isHandsFree = isTalking
        return action
    }

    /// Cancelled, or the recording ended by itself.
    public mutating func reset() { self = WalkieButton() }
}

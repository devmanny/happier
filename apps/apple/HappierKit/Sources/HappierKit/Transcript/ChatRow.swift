import Foundation

/// A rendered transcript row. While the agent works, all it says shows, with the steps between its messages
/// (thinking, tools, events) folded into one `.work` line each. Once it's done, the whole turn is one `.work`
/// line and its answer, and what other sessions reported meanwhile is one `.updates` line. Inside an expanded
/// `.work`, consecutive tools collapse into `.tools`.
public enum ChatRow: Identifiable, Sendable, Equatable {
    case item(ChatItem)
    /// Folded steps, and what was said on the way to the answer. Identified by its first step so expansion
    /// survives the run growing.
    case work(steps: [ChatItem], id: String, inProgress: Bool)
    /// Consecutive tool calls (only inside an expanded `.work`).
    case tools([ToolCall], id: String)
    /// What other sessions reported, one after another, with what the agent did about each when it had nothing to
    /// say to the user. Identified by the first one.
    case updates([ChatItem], id: String)

    public var id: String {
        switch self {
        case .item(let item): item.id
        case .work(_, let id, _): id
        case .tools(_, let id), .updates(_, let id): id
        }
    }

    public var createdAt: Date {
        switch self {
        case .item(let item): item.createdAt
        case .work(let steps, _, _): steps.first?.createdAt ?? .distantPast
        case .tools(let tools, _): tools.last?.createdAt ?? .distantPast
        case .updates(let items, _): items.last?.createdAt ?? .distantPast
        }
    }

    /// The conversation's rows. `working` means the latest turn is still running: all of it shows, and its
    /// latest steps are in progress.
    public static func rows(from items: [ChatItem], working: Bool) -> [ChatRow] {
        // What the user or another session said, and the agent's turn after it.
        var blocks: [(said: ChatItem?, turn: ArraySlice<ChatItem>)] = []
        var start = items.startIndex
        func close(at end: Int) { blocks.append((start == 0 ? nil : items[start - 1], items[start..<end])) }
        for (index, item) in items.enumerated() {
            guard case .userText = item else { continue }
            if index > 0 { close(at: index) }
            start = index + 1
        }
        close(at: items.count)

        // The same answer to each report shows once, the last time (a login that ran out, say).
        var repeated = Set<Int>()
        var later = Set<String>()
        for (index, block) in blocks.enumerated().reversed() {
            guard block.said?.isUpdate == true else {
                later = []
                continue
            }
            guard let answer = answer(of: block.turn), case .agentText(let text) = block.turn[answer] else { continue }
            if !later.insert(text.text).inserted { repeated.insert(index) }
        }

        var rows: [ChatRow] = []
        func gather(_ items: [ChatItem]) {
            if case .updates(let before, let id)? = rows.last { rows[rows.count - 1] = .updates(before + items, id: id) } else {
                rows.append(.updates(items, id: "updates:\(items[0].id)"))
            }
        }
        for (index, block) in blocks.enumerated() {
            let isRunning = working && index == blocks.count - 1
            guard let said = block.said, said.isUpdate else {
                if let said = block.said { rows.append(.item(said)) }
                rows += isRunning ? running(block.turn) : finished(block.turn)
                continue
            }
            if isRunning {
                gather([said])
                rows += running(block.turn)
                continue
            }
            let answer = answer(of: block.turn)
            let shown = block.turn.indices.filter { at in
                guard at == answer else { return block.turn[at].staysVisible || block.turn[at].isSentFile }
                guard case .agentText(let text) = block.turn[at] else { return true }
                return !repeated.contains(index) && !FYIMark.isOn(text.text)
            }
            gather([said] + block.turn.indices.filter { !shown.contains($0) }.map { block.turn[$0] })
            rows += shown.map { .item(block.turn[$0]) }
        }
        return rows
    }

    /// What a turn ends up saying: the last thing that isn't only for the record, if there is one.
    private static func answer(of turn: ArraySlice<ChatItem>) -> Int? {
        func text(_ item: ChatItem) -> String? {
            guard case .agentText(let said) = item, !said.isThinking, said.text.contains(where: { !$0.isWhitespace }) else { return nil }
            return said.text
        }
        return turn.lastIndex { text($0).map { !FYIMark.isOn($0) } ?? false } ?? turn.lastIndex { text($0) != nil }
    }

    /// One line for all the work, where it began, and what stays in the conversation.
    private static func finished(_ turn: ArraySlice<ChatItem>) -> [ChatRow] {
        let answer = answer(of: turn)
        var rows: [ChatRow] = []
        var steps: [ChatItem] = []
        var place: Int?
        for index in turn.indices {
            let item = turn[index]
            if index == answer || item.staysVisible || item.isSentFile {
                rows.append(.item(item))
            } else {
                place = place ?? rows.count
                steps.append(item)
            }
        }
        // After the answer there's nothing to look forward to: what it did then is part of the same work.
        if let place { rows.insert(.work(steps: steps, id: "work:\(steps[0].id)", inProgress: false), at: min(place, rows.lastIndex { $0.isAnswer } ?? place)) }
        return rows
    }

    /// All it says, and the steps in between.
    private static func running(_ turn: ArraySlice<ChatItem>) -> [ChatRow] {
        var rows: [ChatRow] = []
        var run: [ChatItem] = []
        func fold(inProgress: Bool) {
            guard !run.isEmpty else { return }
            rows.append(.work(steps: run, id: "work:\(run[0].id)", inProgress: inProgress))
            run = []
        }
        let lastMessage = turn.lastIndex(where: \.isMessage)
        for index in turn.indices {
            let item = turn[index]
            if item.isMessage {
                fold(inProgress: false)
                rows.append(.item(item))
            } else if item.staysVisible {
                // Questions keep their place after answering; other approvals stay visible
                // while waiting. The steps before them keep folding in place.
                fold(inProgress: index > (lastMessage ?? -1))
                rows.append(.item(item))
            } else {
                run.append(item)
            }
        }
        fold(inProgress: true)
        return rows
    }

    private var isAnswer: Bool { if case .item(.agentText) = self { true } else { false } }

    /// The row where a transcript item is, folded or not.
    public static func rowId(showing itemId: String, in rows: [ChatRow]) -> String? {
        rows.first { row in
            switch row {
            case .item(let item): item.id == itemId
            case .work(let items, _, _), .updates(let items, _): items.contains { $0.id == itemId }
            case .tools(let tools, _): tools.contains { $0.itemId == itemId }
            }
        }?.id
    }

    /// Steps of an expanded `.work`, with runs of two or more tools collapsed into `.tools`.
    public static func groupTools(_ steps: [ChatItem]) -> [ChatRow] {
        var rows: [ChatRow] = []
        var run: [ToolCall] = []
        func flush() {
            if run.count >= 2 {
                rows.append(.tools(run, id: "tools:\(run[0].itemId)"))
            } else {
                rows += run.map { .item(.toolCall($0)) }
            }
            run = []
        }
        for step in steps {
            if case .toolCall(let tool) = step, !tool.isQuestion { run.append(tool) } else {
                flush()
                rows.append(.item(step))
            }
        }
        flush()
        return rows
    }

    /// Seconds the agent worked: from the user's message to the end of the turn.
    public static func workDuration(steps: [ChatItem], startedAt: Date?, endedAt: Date?) -> TimeInterval {
        guard let start = startedAt ?? steps.first?.createdAt, let end = endedAt ?? steps.last?.createdAt else { return 0 }
        return max(0, end.timeIntervalSince(start))
    }
}

private extension ChatItem {
    var staysVisible: Bool {
        switch self {
        case .toolCall(let tool): tool.isQuestion || tool.permission?.status == .pending
        // A model or effort change, a command's line, a notice from the runner ("Aborted by
        // user", "Your queued message is paused…") and where a branch starts are said in the
        // conversation, not folded into the steps they came between.
        case .event(let event): event.kind == "runtime-config-outcome" || event.kind == LocalCommandLine.kind || event.kind == "message"
            || event.kind == "fork"
        default: false
        }
    }

    var isSentFile: Bool { if case .toolCall(let tool) = self { tool.sentFiles != nil } else { false } }

    /// Agent text that isn't thinking, and files the agent sent the user.
    var isMessage: Bool {
        if case .agentText(let text) = self { return !text.isThinking }
        return isSentFile
    }

    /// Something another session said, already in the conversation (one still in line keeps its own row, with
    /// what can be done with it).
    var isUpdate: Bool {
        guard case .userText(let said) = self, !said.isPending else { return false }
        return said.sessionMessageOrigin != nil || said.sessionNotice != nil
    }
}

/// How much of the transcript the conversation draws: the newest rows only. Every update of a
/// working session (several per second) re-lays out what is drawn, so a long session must not
/// draw its whole history; scrolling up to the top widens the window, loading more if needed.
public enum ChatWindow {
    public static let initial = 40
    public static let step = 40

    /// The newest `limit` rows, reaching back to `keeping` when it's older: a reader scrolled up in
    /// the history keeps the first row drawn, so a new message doesn't drop the oldest one and
    /// slide the content up under them.
    public static func visible(_ rows: [ChatRow], limit: Int, keeping: String? = nil) -> ArraySlice<ChatRow> {
        let kept = keeping.flatMap { id in rows.firstIndex { $0.id == id } }.map { rows.count - $0 } ?? 0
        return rows.suffix(max(limit, kept, 0))
    }

    /// The window wide enough to draw `id` (a search match) with a few rows above it.
    public static func limit(including id: String, in rows: [ChatRow], current: Int) -> Int {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return current }
        return max(current, rows.count - index + 10)
    }
}

/// What an `.updates` row says without opening it.
public struct SessionUpdates: Equatable, Sendable {
    public let count: Int
    public let failed: Int
    /// Stopped until someone approves or answers something.
    public let waiting: Int

    public init(count: Int, failed: Int, waiting: Int) {
        self.count = count
        self.failed = failed
        self.waiting = waiting
    }

    public init(_ items: [ChatItem]) {
        let said = items.compactMap { item -> UserText? in if case .userText(let said) = item { said } else { nil } }
        let kinds = said.compactMap { $0.sessionNotice?.kind }
        self.init(count: said.count, failed: kinds.count { $0 == .turnFailed }, waiting: kinds.count { $0 == .blockedPermission || $0 == .blockedQuestion })
    }
}

import Foundation
import Testing
@testable import HappierKit

/// Turn folding: all the agent says shows, while it works and once it's done, with the steps between its
/// messages folded into a line each. For a day a finished turn was one line and its answer, and Manny asked for
/// it back: how the agent got there must always be in sight (29 Dec 2026).
@Suite struct TurnFoldingTests {
    private func tool(_ id: String, pending: Bool = false, at t: Double = 0) -> ChatItem {
        .toolCall(ToolCall(id: id, itemId: "i-\(id)", name: "Bash", input: .null, title: nil, state: .completed, result: nil,
                           permission: pending ? ToolPermission(id: id, status: .pending, kind: .permission, reason: nil, decision: nil) : nil,
                           createdAt: Date(timeIntervalSince1970: t)))
    }
    private func text(_ id: String, thinking: Bool = false, at t: Double = 0) -> ChatItem {
        .agentText(AgentText(id: id, text: id, isThinking: thinking, createdAt: Date(timeIntervalSince1970: t)))
    }
    private func user(_ id: String, at t: Double = 0) -> ChatItem {
        .userText(UserText(id: id, text: id, createdAt: Date(timeIntervalSince1970: t), localId: nil, isPending: false))
    }

    private func shape(_ rows: [ChatRow]) -> [String] {
        rows.map { row in
            switch row {
            case .item(.userText(let u)): "user:\(u.id)"
            case .item(.agentText(let a)): "text:\(a.id)"
            case .item(.toolCall(let t)): "tool:\(t.id)"
            case .item(.event): "event"
            case .work(let steps, _, let inProgress): "work\(steps.count)\(inProgress ? "…" : "")"
            case .tools(let tools, _): "tools\(tools.count)"
            case .updates(let items, _): "updates\(items.count)"
            }
        }
    }

    @Test func aFinishedTurnStillShowsAllItSaidOnTheWay() {
        let items = [user("q"), text(" ", thinking: true), text("narration"), tool("1"), tool("2"), text("answer"), user("q2"), text("short")]
        #expect(shape(ChatRow.rows(from: items, working: false)) == ["user:q", "work1", "text:narration", "work2", "text:answer", "user:q2", "text:short"])
        // Finishing takes nothing away from what was in view while it ran.
        let running = ChatRow.rows(from: Array(items.prefix(5)), working: true)
        #expect(shape(running) == ["user:q", "work1", "text:narration", "work2…"])
        #expect(running.map(\.id) == ChatRow.rows(from: items, working: false).prefix(4).map(\.id))
        // What it did after its answer comes after it.
        #expect(shape(ChatRow.rows(from: [user("q"), tool("1"), text("answer"), tool("2")], working: false)) == ["user:q", "work1", "text:answer", "work1"])
        #expect(shape(ChatRow.rows(from: [user("q"), tool("1"), tool("2")], working: false)) == ["user:q", "work2"])
    }

    /// A thought with words is part of how it got there; one the agent kept to itself is only a step.
    @Test func aThoughtWithWordsShowsUnlessHidden() {
        let items = [user("q"), text(" ", thinking: true), tool("1"), text("plan", thinking: true), tool("2"), text("answer")]
        #expect(shape(ChatRow.rows(from: items, working: false)) == ["user:q", "work2", "text:plan", "work1", "text:answer"])
        #expect(shape(ChatRow.rows(from: Array(items.prefix(5)), working: true)) == ["user:q", "work2", "text:plan", "work1…"])
        // While it reports on another session with nothing to say to the user, it goes with the report.
        #expect(shape(ChatRow.rows(from: [notice("n1"), text("plan", thinking: true), said("a", "<fyi>\nNoted.")], working: false)) == ["updates3"])
    }

    /// Thinking put out of sight (ⓘ › Hide Thinking) goes with the steps around it, where it still opens; all the
    /// agent says stays.
    @Test func hiddenThinkingFoldsWithTheStepsAroundIt() {
        let items = [user("q"), text("plan", thinking: true), tool("1"), text("plan 2", thinking: true), tool("2"), text("narration"),
                     text("plan 3", thinking: true), text("answer")]
        let hidden = ChatRow.rows(from: items, working: false, hidingThinking: true)
        #expect(shape(hidden) == ["user:q", "work4", "text:narration", "work1", "text:answer"])
        #expect(ChatRow.rowId(showing: "plan 2", in: hidden) == hidden[1].id)
        // The turn that's running shows it's thinking in its line.
        #expect(shape(ChatRow.rows(from: Array(items.prefix(4)), working: true, hidingThinking: true)) == ["user:q", "work3…"])
    }

    @Test func nothingYouSaidIsLost() {
        #expect(shape(ChatRow.rows(from: [user("q"), user("q2"), user("q3")], working: false)) == ["user:q", "user:q2", "user:q3"])
        #expect(shape(ChatRow.rows(from: [text("hello"), user("q")], working: true)) == ["text:hello", "user:q"])
        #expect(ChatRow.rows(from: [], working: true).isEmpty)
    }

    @Test func whatWasSaidOnlyForTheRecordShowsToo() {
        let noted = ChatItem.agentText(AgentText(id: "noted", text: "<fyi>\nThe child goes on.", isThinking: false, createdAt: .distantPast))
        #expect(shape(ChatRow.rows(from: [user("q"), text("answer"), noted], working: false)) == ["user:q", "text:answer", "text:noted"])
        #expect(shape(ChatRow.rows(from: [user("q"), noted], working: false)) == ["user:q", "text:noted"])
    }

    // MARK: What other sessions report

    private func notice(_ id: String, failed: Bool = false) -> ChatItem {
        let event = failed ? "stopped with an error: x" : "finished its turn and is now idle, waiting for input"
        let text = """
        [Happier automatic notice — child session event, not a user message]
        Child session: "Prices" (id: \(id))
        Event: \(event)
        To reply to it, run: happier session send \(id) "<your message>"
        Communicate only with your direct parent and your direct children; never relay to, or contact, grandparents or grandchildren.
        """
        return .userText(UserText(id: id, text: text, createdAt: .distantPast, localId: nil, isPending: false))
    }
    private func said(_ id: String, _ text: String) -> ChatItem { .agentText(AgentText(id: id, text: text, isThinking: false, createdAt: .distantPast)) }

    @Test func reportsInARowAreOneLine() {
        let items = [user("q"), text("done"), notice("n1"), tool("1"), said("a", "<fyi>\nNoted."), notice("n2", failed: true), said("b", "<fyi>\nNoted.")]
        let rows = ChatRow.rows(from: items, working: false)
        #expect(shape(rows) == ["user:q", "text:done", "updates5"])
        guard case .updates(let updates, let id) = rows[2] else { return }
        // It keeps its place, open or not, as more arrive.
        #expect(id == ChatRow.rows(from: Array(items.prefix(3)), working: false)[2].id)
        #expect(SessionUpdates(updates) == SessionUpdates(count: 2, failed: 1, waiting: 0))
    }

    @Test func whatTheAgentHasToSayAboutThemShows() {
        let items = [notice("n1"), said("a", "The prices are ready."), notice("n2"), tool("1"), said("b", "<fyi>\nNoted.")]
        #expect(shape(ChatRow.rows(from: items, working: false)) == ["updates1", "text:a", "updates3"])
        // With how it got there.
        let looked = [notice("n1"), tool("1"), text("narration"), tool("2"), said("a", "The prices are ready.")]
        #expect(shape(ChatRow.rows(from: looked, working: false)) == ["updates1", "work1", "text:narration", "work1", "text:a"])
        // While it's looking into it, its steps show as always.
        #expect(shape(ChatRow.rows(from: [notice("n1"), tool("1")], working: true)) == ["updates1", "work1…"])
    }

    /// "Login reached its time limit", once for each report that came in.
    @Test func theSameAnswerToEachReportShowsOnce() {
        let items = [notice("n1"), said("a", "Log in."), notice("n2"), said("b", "Log in."), said("c", "Log in."), notice("n3"), said("d", "Log in."),
                     user("q"), said("e", "Log in.")]
        #expect(shape(ChatRow.rows(from: items, working: false)) == ["updates6", "text:d", "user:q", "text:e"])
    }

    @Test func aReportWaitingItsTurnIsNotInTheLineYet() {
        guard case .userText(var waiting) = notice("n1") else { return }
        waiting.isPending = true
        #expect(shape(ChatRow.rows(from: [.userText(waiting)], working: false)) == ["user:n1"])
    }

    @Test func findsWhatIsFolded() {
        let rows = ChatRow.rows(from: [user("q"), tool("1"), text("narration"), text("answer"), notice("n1"), said("a", "<fyi>\nNoted.")], working: false)
        #expect(ChatRow.rowId(showing: "i-1", in: rows) == "work:i-1")
        #expect(ChatRow.rowId(showing: "narration", in: rows) == "narration")
        #expect(ChatRow.rowId(showing: "answer", in: rows) == "answer")
        #expect(ChatRow.rowId(showing: "a", in: rows) == rows.last?.id)
        #expect(ChatRow.rowId(showing: "gone", in: rows) == nil)
    }

    @Test func runningTurnShowsItsMessagesAndFoldsTheStepsInProgress() {
        let items = [user("q"), text("narration"), tool("1")]
        #expect(shape(ChatRow.rows(from: items, working: true)) == ["user:q", "text:narration", "work1…"])
        // Only the latest run of a running turn is in progress.
        let more = [user("q"), tool("1"), text("narration"), tool("2")]
        #expect(shape(ChatRow.rows(from: more, working: true)) == ["user:q", "work1", "text:narration", "work1…"])
    }

    @Test func modelChangeAndCommandLinesStayOutOfTheFoldedSteps() {
        func event(_ kind: String) -> ChatItem {
            .event(TranscriptEvent(id: kind, kind: kind, data: ["message": "Model changed to Opus 5.5", "text": "/mcp"], createdAt: .distantPast))
        }
        let items = [user("q"), tool("1"), event("runtime-config-outcome"), tool("2"), event("local-command"), text("done")]
        #expect(shape(ChatRow.rows(from: items, working: false)) == ["user:q", "work1", "event", "work1", "event", "text:done"])
        // Other events (a ready, a switch) still fold with the steps.
        #expect(shape(ChatRow.rows(from: [user("q"), tool("1"), event("switch"), text("done")], working: false)) == ["user:q", "work2", "text:done"])
    }

    @Test func aNoticeFromTheRunnerStaysInTheConversation() {
        // "Claude's terminal did not become ready…": said to the user, so it isn't folded away.
        let notice = ChatItem.event(TranscriptEvent(id: "n", kind: "message", data: ["message": "Your queued message is paused"], createdAt: .distantPast))
        #expect(shape(ChatRow.rows(from: [user("q"), tool("1"), notice], working: false)) == ["user:q", "work1", "event"])
        #expect(shape(ChatRow.rows(from: [user("q"), notice, tool("1"), text("done")], working: false)) == ["user:q", "event", "work1", "text:done"])
    }

    @Test func pendingApprovalsStayVisible() {
        let items = [user("q"), tool("1"), tool("2", pending: true)]
        #expect(shape(ChatRow.rows(from: items, working: true)) == ["user:q", "work1…", "tool:2"])
    }

    @Test func answeredQuestionsStayVisibleOutsideFoldedWorkAndToolGroups() {
        let question = ChatItem.toolCall(ToolCall(
            id: "question", itemId: "i-question", name: "AskUserQuestion",
            input: ["questions": [["question": "Where?", "options": ["Calendar", "Reminder"]]]],
            title: nil, state: .completed, result: ["answers": ["Where?": ["Calendar"]]],
            permission: nil, createdAt: .distantPast))
        let items = [tool("before"), question, tool("after"), text("done")]
        #expect(shape(ChatRow.rows(from: items, working: false)) == ["work1", "tool:question", "work1", "text:done"])
        #expect(shape(ChatRow.groupTools(items)) == ["tool:before", "tool:question", "tool:after", "text:done"])
    }

    /// A file the agent sent reaches the user like a message: it stays out of the folded steps.
    @Test func sentFilesShowLikeAMessage() {
        func sendFile(_ id: String, state: ToolCall.State) -> ChatItem {
            .toolCall(ToolCall(id: id, itemId: "i-\(id)", name: "SendUserFile", input: ["files": ["/r/report.pdf"], "status": "normal"],
                               title: nil, state: state, result: nil, permission: nil, createdAt: .distantPast))
        }
        let items = [user("q"), tool("1"), sendFile("file", state: .completed), tool("2"), text("done")]
        #expect(shape(ChatRow.rows(from: items, working: false)) == ["user:q", "work1", "tool:file", "work1", "text:done"])
        // Mid-turn, the steps before it are done; only the ones after it are in progress.
        #expect(shape(ChatRow.rows(from: Array(items.prefix(4)), working: true)) == ["user:q", "work1", "tool:file", "work1…"])
        // A send that failed delivered nothing: it folds as a failed step.
        #expect(shape(ChatRow.rows(from: [user("q"), sendFile("file", state: .error), text("done")], working: false)) == ["user:q", "work1", "text:done"])
    }

    @Test func expandedStepsGroupConsecutiveTools() {
        let steps = [text("a"), tool("1"), tool("2"), text("b"), tool("3")]
        #expect(shape(ChatRow.groupTools(steps)) == ["text:a", "tools2", "text:b", "tool:3"])
    }

    @Test func workIdStaysStableAsTheTurnGrows() {
        let before = ChatRow.rows(from: [user("q"), tool("1")], working: true)
        let after = ChatRow.rows(from: [user("q"), tool("1"), tool("2"), text("done")], working: false)
        #expect(before[1].id == after[1].id)
    }

    @Test func workDurationSpansFromTheUserMessageToTheLastStep() {
        let rows = ChatRow.rows(from: [user("q", at: 100), tool("1", at: 130), text("answer", at: 292)], working: false)
        guard case .work(let steps, _, _) = rows[1] else { Issue.record("no work row"); return }
        #expect(ChatRow.workDuration(steps: steps, startedAt: Date(timeIntervalSince1970: 100), endedAt: Date(timeIntervalSince1970: 292)) == 192)
    }

    @Test func drawsOnlyTheNewestRowsAndWidensToReachAMatch() {
        let rows = (0..<500).map { ChatRow.item(user("u\($0)")) }
        #expect(ChatWindow.visible(rows, limit: ChatWindow.initial).first?.id == "u\(500 - ChatWindow.initial)")
        #expect(ChatWindow.visible(rows, limit: 10_000).count == 500)
        // Jumping to an older search match widens the window just enough (plus a little context).
        let limit = ChatWindow.limit(including: "u100", in: rows, current: ChatWindow.initial)
        #expect(ChatWindow.visible(rows, limit: limit).contains { $0.id == "u100" })
        #expect(ChatWindow.limit(including: "u480", in: rows, current: ChatWindow.initial) == ChatWindow.initial)
    }

    @Test func aReaderScrolledUpKeepsTheFirstDrawnRowAsNewRowsArrive() {
        let rows = (0..<100).map { ChatRow.item(user("u\($0)")) }
        let start = ChatWindow.visible(rows, limit: ChatWindow.initial).first?.id
        // Two new messages arrive while the reader is up in the history: nothing drawn above them
        // is dropped, so the content doesn't slide under the reader.
        let grown = rows + [ChatRow.item(user("u100")), ChatRow.item(user("u101"))]
        #expect(ChatWindow.visible(grown, limit: ChatWindow.initial, keeping: start).first?.id == start)
        // Back at the end (no row kept) the window is the newest rows again.
        #expect(ChatWindow.visible(grown, limit: ChatWindow.initial, keeping: nil).first?.id == "u62")
        // A kept row inside the newest rows doesn't shrink the window, and one that's gone is ignored.
        #expect(ChatWindow.visible(grown, limit: ChatWindow.initial, keeping: "u90").count == ChatWindow.initial)
        #expect(ChatWindow.visible(grown, limit: ChatWindow.initial, keeping: "gone").count == ChatWindow.initial)
    }
}

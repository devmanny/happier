import Foundation
import Testing
@testable import HappierKit

/// Auto read: each new agent message is read in turn; one arriving mid-reading waits its turn
/// instead of cutting in, and the player can jump a whole message back or ahead.
struct ReadAloudQueueTests {
    @Test func moreOfAMessageIsReadWhereverItIs() {
        var queue = ReadAloudQueue()
        _ = queue.enqueue(a)
        _ = queue.enqueue(b)
        // Being read now: the new part is appended to this reading.
        #expect(queue.grow(id: "a", text: "First. More.", added: "More.") == .appendToCurrent("More."))
        // Still waiting: it just waits with all its text.
        #expect(queue.grow(id: "b", text: "Second. More.", added: "More.") == .updated)
        #expect(queue.advance() == .init(id: "b", text: "Second. More."))
        // Already read: the new part comes back as its own block, after the others.
        #expect(queue.grow(id: "a", text: "First. More. Even more.", added: "Even more.") == .queued)
        #expect(queue.waiting == 1)
        #expect(queue.advance()?.text == "Even more.")
        // Idle: it starts right away.
        #expect(queue.advance() == nil)
        if case .started(let block) = queue.grow(id: "b", text: "Second. More. Last.", added: "Last.") {
            #expect(block.text == "Last.")
        } else {
            Issue.record("An idle queue reads the new part at once")
        }
    }

    private let a = ReadAloudQueue.Block(id: "a", text: "First.")
    private let b = ReadAloudQueue.Block(id: "b", text: "Second.")
    private let c = ReadAloudQueue.Block(id: "c", text: "Third.")

    @Test func aMessageArrivingMidReadingWaitsItsTurn() {
        var queue = ReadAloudQueue()
        #expect(queue.enqueue(a) == a)          // nothing playing: starts now
        #expect(queue.enqueue(b) == nil)        // a is playing: b waits
        #expect(queue.enqueue(b) == nil)        // and only once
        #expect(queue.current == a)
        #expect(queue.waiting == 1)
        #expect(queue.advance() == b)           // a finished
        #expect(queue.advance() == nil)         // b finished, nothing left: idle
        #expect(queue.current == nil)
        #expect(queue.enqueue(c) == c)          // idle again: the next one starts right away
    }

    @Test func jumpsAWholeMessageBackAndAhead() {
        var queue = ReadAloudQueue()
        _ = queue.enqueue(a)
        _ = queue.enqueue(b)
        _ = queue.enqueue(c)
        #expect(!queue.hasPrevious)
        #expect(queue.advance() == b)
        #expect(queue.hasPrevious && queue.hasNext)
        #expect(queue.previous() == a)
        #expect(queue.advance() == b)
        #expect(queue.advance() == c)
        #expect(!queue.hasNext)
        // Finished the last one: "back" replays it.
        #expect(queue.advance() == nil)
        #expect(queue.previous() == c)
    }

    @Test func readingOneMessageByHandReplacesTheQueue() {
        var queue = ReadAloudQueue()
        _ = queue.enqueue(a)
        _ = queue.enqueue(b)
        _ = queue.play([c])
        #expect(queue.current == c)
        #expect(queue.waiting == 0)
        #expect(!queue.hasPrevious)
    }
}

/// Which agent messages auto read takes: only ones that arrived after it was turned on, and only
/// once complete (followed by something else, or the turn over), never the thinking.
struct AutoReadCursorTests {
    @Test func onlyMessagesThatChangedAreLookedAtAgain() {
        var cursor = AutoReadCursor(existing: [])
        var items = (0..<100).map { agent("m\($0)", "Mensaje \($0) completo.") }
        items.append(agent("live", "Empieza"))
        _ = cursor.take(items, turnActive: false)
        let before = cursor.examinedCount
        items[items.count - 1] = agent("live", "Empieza y sigue")
        #expect(cursor.take(items, turnActive: false) == [.grew(id: "live", added: "y sigue", text: "Empieza y sigue")])
        #expect(cursor.examinedCount - before == 1)
    }

    @Test func recordingDiscardsAnUnfinishedPreviousReplyAndReadsTheNextAnswer() {
        var cursor = AutoReadCursor(existing: [])
        let unfinished = agent("old", "Earlier reply")
        #expect(cursor.take([unfinished], turnActive: true).isEmpty)
        #expect(cursor.take([unfinished], turnActive: true, recording: true).isEmpty)
        let afterSending = [agent("old", "Earlier reply finished."), user("voice"), agent("new", "Your new answer.")]
        #expect(cursor.take(afterSending, turnActive: false) == [.new(.init(id: "new", text: "Your new answer."))])
    }

    @Test func repliesArrivingDuringRecordingNeitherSpeakNorReturnAsBacklog() {
        var cursor = AutoReadCursor(existing: [])
        #expect(cursor.take([agent("before", "Reading now.")], turnActive: false).count == 1)
        #expect(cursor.take([agent("before", "Reading now. More."), agent("during", "Arrived during recording.")],
                            turnActive: false, recording: true).isEmpty)
        // The transcript can be paged; skipped message identities must survive a smaller window.
        #expect(cursor.take([agent("during", "Arrived during recording.")], turnActive: false, recording: true).isEmpty)
        #expect(cursor.take([agent("before", "Reading now. More. Late."), agent("during", "Arrived during recording."),
                             user("voice"), agent("answer", "Latest answer.")], turnActive: false)
            == [.new(.init(id: "answer", text: "Latest answer."))])
    }

    /// Agent messages stream in: one already taken keeps growing, and only the new part is read.
    @Test func aMessageThatKeepsGrowingHandsOverOnlyTheNewPart() {
        var cursor = AutoReadCursor(existing: [])
        #expect(cursor.take([agent("m", "Hola."), user("u")], turnActive: true) == [.new(.init(id: "m", text: "Hola."))])
        #expect(cursor.take([agent("m", "Hola. Ya revisé el código."), user("u")], turnActive: true)
            == [.grew(id: "m", added: "Ya revisé el código.", text: "Hola. Ya revisé el código.")])
        #expect(cursor.take([agent("m", "Hola. Ya revisé el código."), user("u")], turnActive: false).isEmpty)
    }

    private func agent(_ id: String, _ text: String, thinking: Bool = false) -> ChatItem {
        .agentText(AgentText(id: id, text: text, isThinking: thinking, createdAt: .now))
    }

    private func user(_ id: String) -> ChatItem {
        .userText(UserText(id: id, text: "hi", createdAt: .now, localId: nil, isPending: false))
    }

    @Test func readsOnlyNewCompleteMessages() {
        var cursor = AutoReadCursor(existing: [agent("old", "Already here.")])
        // Still being written at the end of a running turn: not yet.
        #expect(cursor.take([agent("old", "Already here."), user("u"), agent("m1", "Work")], turnActive: true).isEmpty)
        // Something came after it: it's complete.
        let next = cursor.take([agent("old", "Already here."), user("u"), agent("m1", "Working on it."), agent("t", "…", thinking: true), agent("m2", "Done")],
                               turnActive: true)
        #expect(next == [.new(.init(id: "m1", text: "Working on it."))])
        // The turn ended: the last one is complete too, and nothing is read twice.
        let last = cursor.take([agent("old", "Already here."), user("u"), agent("m1", "Working on it."), agent("t", "…", thinking: true), agent("m2", "Done.")],
                               turnActive: false)
        #expect(last == [.new(.init(id: "m2", text: "Done."))])
        #expect(cursor.take([agent("m2", "Done.")], turnActive: false).isEmpty)
    }
    @Test func thePlayerShowsOnlyInTheWindowOfTheSessionBeingRead() {
        var queue = ReadAloudQueue()
        // Nothing is read: no window shows it.
        #expect(!queue.showsPlayer(in: "a", picked: nil, autoRead: "a"))
        // Auto read of session a: only a's window, even when b's window is open too.
        _ = queue.enqueue(.init(id: "m1", text: "Hello."))
        #expect(queue.showsPlayer(in: "a", picked: nil, autoRead: "a"))
        #expect(!queue.showsPlayer(in: "b", picked: nil, autoRead: "a"))
        // A message picked by hand in b replaces the queue: the player moves to b.
        _ = queue.play([.init(id: "hi", text: "Hi.", picked: true)])
        #expect(queue.showsPlayer(in: "b", picked: "b", autoRead: "a"))
        #expect(!queue.showsPlayer(in: "a", picked: "b", autoRead: "a"))
        // Picked outside any known conversation: every window shows it, as nothing says whose it is.
        #expect(queue.showsPlayer(in: "a", picked: nil, autoRead: "a"))
    }

    /// Read from Here: that message and the agent's after it, one after another, to catch up.
    @Test func readsFromAMessageDown() {
        let items = [user("u1"), agent("m1", "First."), agent("t", "Hmm", thinking: true), agent("n", "<fyi>\nThe child goes on."),
                     user("u2"), agent("m2", " Second. "), agent("empty", " ")]
        func ids(from id: String, laterLast: Bool = false) -> [String] {
            ReadAloudQueue.recap(of: items, from: id, lastComesLater: laterLast).map(\.id)
        }
        // What's only for the record isn't read, unless it's the one you chose.
        #expect(ids(from: "m1") == ["m1", "m2"])
        #expect(ids(from: "n") == ["n", "m2"])
        // Said on the way to an answer: folded in the conversation, so not in the recap either, unless it's
        // where you start.
        let turn = [user("u1"), agent("w1", "Looking."), agent("w2", "Still looking."), agent("m1", "Found it."), user("u2"), agent("w3", "Going."), agent("m2", "Gone.")]
        #expect(ReadAloudQueue.recap(of: turn, from: "u1", lastComesLater: false).map(\.id) == ["m1", "m2"])
        #expect(ReadAloudQueue.recap(of: turn, from: "w2", lastComesLater: false).map(\.id) == ["w2", "m1", "m2"])
        #expect(ReadAloudQueue.recap(of: turn, from: "u1", working: true, lastComesLater: false).map(\.id) == ["m1", "w3", "m2"])
        // From yours, what it answered; from the last one, only that.
        #expect(ids(from: "u2") == ["m2"])
        #expect(ids(from: "m2") == ["m2"])
        #expect(ids(from: "gone").isEmpty)
        let growing = Array(items.dropLast())
        // Auto read brings the one still being written once it's whole.
        #expect(ReadAloudQueue.recap(of: growing, from: "m1", lastComesLater: true).map(\.text) == ["First."])
        #expect(ReadAloudQueue.recap(of: growing, from: "m1", lastComesLater: false).map(\.text) == ["First.", "Second."])
    }

    @Test func whatArrivesDuringARecapIsReadAfterIt() {
        let b = ReadAloudQueue.Block(id: "b", text: "Second."), c = ReadAloudQueue.Block(id: "c", text: "Third.")
        var queue = ReadAloudQueue()
        _ = queue.enqueue(c)
        // It takes the place of what was being read.
        #expect(queue.play([.init(id: "a", text: "First.", picked: true), .init(id: "b", text: "Second.", picked: true)])?.id == "a")
        #expect(queue.waiting == 1)
        #expect(queue.enqueue(b) == nil)
        #expect(queue.waiting == 1)
        #expect(queue.enqueue(c) == nil)
        // The player stays with the conversation being caught up on, then goes to auto read's.
        #expect(queue.showsPlayer(in: "x", picked: "x", autoRead: "y"))
        #expect(queue.advance()?.id == "b")
        #expect(queue.showsPlayer(in: "x", picked: "x", autoRead: "y"))
        #expect(queue.advance() == c)
        #expect(queue.showsPlayer(in: "y", picked: "x", autoRead: "y"))
        #expect(queue.play([]) == nil)
    }

    @Test func autoReadSkipsWhatIsOnlyForTheRecord() {
        var cursor = AutoReadCursor(existing: [])
        let items = [agent("n", "<fyi>\nThe child goes on."), agent("m", "It's done.")]
        #expect(cursor.take(items, turnActive: false) == [.new(.init(id: "m", text: "It's done."))])
    }

    @Test func readsFromARoomMessageDown() {
        func message(_ seq: Int, _ author: AgentRoomMessage.Author, _ text: String) -> AgentRoomMessage {
            AgentRoomMessage(roomId: "r", seq: seq, at: 0, author: author, text: text, mentions: [])
        }
        let ana = AgentRoomMessage.Author.agent(id: "a", name: "Ana", emoji: nil, sessionId: nil)
        let messages = [message(3, ana, "Third."), message(1, ana, "First."), message(2, .user, "And?"), message(4, ana, "<fyi>\nNoted.")]
        #expect(ReadAloudQueue.recap(of: messages, from: 1).map(\.text) == ["First.", "Third."])
        #expect(ReadAloudQueue.recap(of: messages, from: 2).map(\.text) == ["Third."])
    }
}

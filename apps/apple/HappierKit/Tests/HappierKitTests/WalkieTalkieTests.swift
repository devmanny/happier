import AVFoundation
import Foundation
import Testing
@testable import HappierKit

/// The walkie-talkie: one conversation of the account receives what's said while holding the
/// watch's button.
struct WalkieTalkieTests {
    private func session(_ id: String, title: String, updated: Double, archived: Bool = false, parent: String? = nil) throws -> Session {
        var values: [String: JSONValue] = ["flavor": "claude", "summary": ["text": .string(title), "updatedAt": 1]]
        if let parent { values["spawnedBySessionV1"] = ["v": 1, "parentSessionId": .string(parent)] }
        let metadata = String(decoding: try JSONValue.object(values).encoded(), as: UTF8.self)
        var row: [String: JSONValue] = ["id": .string(id), "seq": 0, "createdAt": 1, "updatedAt": .number(updated), "active": true,
                                        "activeAt": .number(updated), "encryptionMode": "plain", "metadata": .string(metadata),
                                        "metadataVersion": 1, "agentStateVersion": 1]
        if archived { row["archivedAt"] = .number(updated) }
        return try Session(row: .object(row), keys: nil)
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "walkie-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: The account's receiver

    @Test func theReceiverIsAnAccountSettingLikeAnyOther() {
        let settings = AccountSettings(values: ["other": 1])
        #expect(settings.walkieSessionId == nil)
        let on = settings.merging(settings.delta(walkieSessionId: "s1"))
        #expect(on.walkieSessionId == "s1")
        #expect(on.values["other"] == 1)
        #expect(on.merging(on.delta(walkieSessionId: nil)).walkieSessionId == nil)
    }

    // MARK: What the watch knows

    @Test func theWatchGetsTheReceiverAndWhatElseItCanPick() throws {
        let sessions = try (1...30).map { try session("s\($0)", title: "Chat \($0)", updated: Double(100 - $0)) }
        let walkie = WalkieContext(targetId: "s25", sessions: sessions, hasComputer: true)
        #expect(walkie.target?.title == "Chat 25")
        #expect(walkie.choices.count == WalkieContext.maxChoices)
        // The receiver is always there to be shown, even when it's old.
        #expect(walkie.choices.contains { $0.sessionId == "s25" })
        #expect(walkie.choices.first?.sessionId == "s1")
    }

    /// Manny, Dec 2026: the pinned ones first, in the order the iPhone lists them: by their latest
    /// activity, that of the conversations they started included, not by when they were pinned.
    @Test func thePinnedOnesGoFirstInTheOrderOfTheList() throws {
        var sessions = try (1...30).map { try session("s\($0)", title: "Chat \($0)", updated: Double(100 - $0)) }
        let pinned = ["s20", "s3", "s25", "gone"]
        let walkie = WalkieContext(targetId: "s28", sessions: sessions, pinned: pinned, hasComputer: true)
        #expect(walkie.choices.prefix(5).map(\.sessionId) == ["s3", "s20", "s25", "s1", "s2"])
        #expect(walkie.choices.filter { $0.pinned == true }.map(\.sessionId) == ["s3", "s20", "s25"])
        #expect(walkie.choices.count == WalkieContext.maxChoices)
        #expect(walkie.target?.sessionId == "s28")
        #expect(Set(walkie.choices.map(\.sessionId)).count == walkie.choices.count)
        // One it started just answered.
        sessions.insert(try session("child", title: "Hija", updated: 200, parent: "s25"), at: 0)
        let after = WalkieContext(targetId: "s28", sessions: sessions, pinned: pinned, hasComputer: true)
        #expect(after.choices.prefix(4).map(\.sessionId) == ["s25", "s3", "s20", "s1"])
        #expect(after.choices.prefix(3).map(\.sessionId) == SessionSidebar.groups(sessions, pinned: pinned).pinned.map(\.id))
    }

    /// The iPhone, just woken by the watch, knows the conversations before the pins: "not known yet"
    /// isn't "none", or the watch loses them until it's next opened.
    @Test func pinsNotKnownYetAreTheOnesFromBefore() throws {
        let sessions = try (1...5).map { try session("s\($0)", title: "Chat \($0)", updated: Double(100 - $0)) }
        let settings = AccountSettings(values: [:])
        let saved = WalkieContext(targetId: nil, sessions: sessions, pinned: ["s4", "s5"], hasComputer: true)
        let waking = WalkieContext.current(settings: settings, sessions: sessions, pinned: nil, loaded: true, hasComputer: true, saved: saved)
        #expect(waking?.choices.map(\.sessionId) == ["s4", "s5", "s1", "s2", "s3"])
        // Known, and there are none.
        let none = WalkieContext.current(settings: settings, sessions: sessions, pinned: [], loaded: true, hasComputer: true, saved: saved)
        #expect(none?.choices.map(\.sessionId) == ["s1", "s2", "s3", "s4", "s5"])
    }

    /// Manny, Dec 2026: he talks to the ones in charge, not to the conversations they started.
    @Test func theOnesAnotherStartedAreNotOffered() throws {
        let sessions = [try session("child", title: "Hija", updated: 9, parent: "a"), try session("a", title: "A", updated: 8),
                        try session("orphan", title: "Sin madre", updated: 7, parent: "gone"),
                        try session("left", title: "Madre archivada", updated: 6, parent: "old"), try session("old", title: "Old", updated: 5, archived: true)]
        #expect(WalkieContext(targetId: "a", sessions: sessions, pinned: ["child"], hasComputer: true).choices.map(\.sessionId) == ["a", "orphan", "left"])
        // Unless you chose one yourself as the receiver, in its own menu.
        let chosen = WalkieContext(targetId: "child", sessions: sessions, hasComputer: true)
        #expect(chosen.target?.sessionId == "child" && chosen.choices.count == 4)
    }

    @Test func aReceiverThatIsGoneIsNoReceiver() throws {
        let sessions = [try session("a", title: "A", updated: 2), try session("b", title: "B", updated: 1, archived: true)]
        #expect(WalkieContext(targetId: "x", sessions: sessions, hasComputer: true).target == nil)
        #expect(WalkieContext(targetId: "b", sessions: sessions, hasComputer: true).target == nil)
    }

    @Test func itTravelsWithTheWatchsSummaryAndIsRemembered() throws {
        let walkie = WalkieContext(targetId: "a", sessions: [try session("a", title: "A", updated: 1)], hasComputer: true)
        let context = WatchContext(attention: AttentionSnapshot(total: 0, items: [], updatedAt: .now),
                                   activity: ActivitySnapshot(working: [], recent: [], usage: [], updatedAt: .now), walkie: walkie)
        #expect(WatchContext(dictionary: context.dictionary)?.walkie == walkie)
        var older = context.dictionary
        older["walkie"] = nil
        #expect(WatchContext(dictionary: older)?.walkie == nil)
        let defaults = try #require(UserDefaults(suiteName: "walkie-\(UUID().uuidString)"))
        context.save(to: defaults)
        #expect(WatchContext.load(from: defaults)?.walkie == walkie)
    }

    @Test func pickingAnotherReceiverShowsItRightAway() throws {
        let sessions = [try session("a", title: "A", updated: 2), try session("b", title: "B", updated: 1)]
        let walkie = WalkieContext(targetId: nil, sessions: sessions, hasComputer: true)
        #expect(walkie.aimed(at: "b").target?.title == "B")
        #expect(walkie.aimed(at: "b").choices == walkie.choices)
        // Not one it can pick: it stays as it was.
        #expect(walkie.aimed(at: "x") == walkie)
    }

    @Test func whatThePhoneHasntLoadedYetDoesntUndoTheReceiver() throws {
        let sessions = [try session("a", title: "A", updated: 2), try session("b", title: "B", updated: 1)]
        let saved = WalkieContext(targetId: "b", sessions: sessions, hasComputer: true)
        // Just launched: no sessions, then no settings.
        #expect(WalkieContext.current(settings: nil, sessions: [], loaded: false, hasComputer: true, saved: saved) == saved)
        #expect(WalkieContext.current(settings: nil, sessions: sessions, loaded: true, hasComputer: true, saved: saved)?.targetId == "b")
        // Loaded: the account's settings decide, off included.
        let off = AccountSettings(values: [:])
        #expect(WalkieContext.current(settings: off, sessions: sessions, loaded: true, hasComputer: true, saved: saved)?.targetId == nil)
        let a = off.merging(off.delta(walkieSessionId: "a"))
        #expect(WalkieContext.current(settings: a, sessions: sessions, loaded: true, hasComputer: false, saved: saved)
            == WalkieContext(targetId: "a", sessions: sessions, hasComputer: false))
    }

    // MARK: The cards

    @Test func theCardsKeepTheirPlaceWhileYoureLooking() throws {
        func choices(_ ids: [String]) throws -> [WalkieContext.Choice] {
            WalkieContext(targetId: nil, sessions: try ids.map { try session($0, title: "Chat \($0)", updated: 1) }, hasComputer: true).choices
        }
        let before = try choices(["a", "b", "c"])
        // "c" answered and went first, "d" is new, "b" is gone: what's on screen doesn't jump.
        #expect(WalkieContext.arranged(try choices(["d", "c", "a"]), after: before).map(\.sessionId) == ["a", "c", "d"])
        #expect(WalkieContext.arranged(try choices(["c", "a"]), after: []).map(\.sessionId) == ["c", "a"])
        // Pinned meanwhile: on top all the same.
        let pinned = WalkieContext(targetId: nil, sessions: try ["a", "b", "c", "d"].map { try session($0, title: $0, updated: 1) }, pinned: ["c", "d"], hasComputer: true)
        let shown = WalkieContext.arranged(pinned.choices, after: before).map(\.sessionId)
        #expect(Set(shown.prefix(2)) == ["c", "d"] && Array(shown.suffix(2)) == ["a", "b"])
    }

    /// Manny, 27 Dec 2026: "I want to go up and it takes me down". The system counts turning up as more.
    @Test func turningTheCrownUpGoesUpTheList() {
        let second = WalkieCrown.turn(of: 1)
        #expect(WalkieCrown.index(at: second + 1) == 0)
        #expect(WalkieCrown.index(at: second - 1) == 2)
        #expect(WalkieCrown.index(at: second - 0.3) == 1)
        let range = WalkieCrown.range(count: 15)
        #expect(WalkieCrown.index(at: range.upperBound) == 0 && WalkieCrown.index(at: range.lowerBound) == 14)
        // One card, or none yet: still a range.
        #expect(WalkieCrown.range(count: 1).lowerBound < 0 && WalkieCrown.range(count: 0).lowerBound < 0)
    }

    /// The summary of an iPhone app from before the pins were told apart.
    @Test func aChoiceWithoutItsPinIsRead() throws {
        let choice = try JSONDecoder().decode(WalkieContext.Choice.self, from: Data(#"{"sessionId":"a","title":"A"}"#.utf8))
        #expect(choice.pinned == nil)
    }

    // MARK: What was said there

    private func said(_ id: String, _ text: String, thinking: Bool = false, seq: Int? = nil) -> ChatItem {
        .agentText(AgentText(id: id, seq: seq, text: text, isThinking: thinking, createdAt: .now))
    }

    private func asked(_ id: String, _ text: String) -> ChatItem {
        .userText(UserText(id: id, text: text, createdAt: .now, localId: nil, isPending: false))
    }

    private let answer = String(repeating: "Ya quedó lo de las facturas. ", count: 12)

    @Test func theCardShowsTheAnswerAndNotTheAsidesAfterIt() {
        let words = WalkieWords(items: [asked("u", "¿Cómo va?"), said("1", answer), said("2", "No se encontró más info."), said("3", "No se encontró más info.")],
                                working: false)
        #expect(words.main?.id == "1")
        #expect(words.laterThanMain == 2)
        // All of them are there to go back through, newest last.
        #expect(words.lines.map(\.id) == ["u", "1", "2", "3"])
        #expect(words.lines.first?.mine == true)
    }

    @Test func aShortAnswerToYourLastMessageIsTheAnswer() {
        let words = WalkieWords(items: [said("1", answer), asked("u", "¿Ya lo mandaste?"), said("2", "Sí, ya.")], working: false)
        #expect(words.main?.id == "2")
        #expect(words.laterThanMain == 0)
    }

    @Test func whileItHasntAnsweredTheCardShowsWhatItSaidBefore() {
        let words = WalkieWords(items: [said("1", answer), asked("u", "¿Y lo otro?"), said("t", "Pienso…", thinking: true)], working: true)
        #expect(words.main?.id == "1")
        #expect(words.working)
        #expect(WalkieWords(items: [], working: false).main == nil)
    }

    @Test func aLongConversationFitsInAMessageToTheWatch() throws {
        let long = String(repeating: "ñandú ", count: 4_000)
        let words = WalkieWords(items: (1...30).map { said("\($0)", long) }, working: false)
        #expect(try JSONEncoder().encode(words).count < 60_000)
        #expect(words.lines.last?.id == "30")
        #expect(words.lines.count > 1)
    }

    @Test func whatYouSaidShowsAboveItsAnswerAndByItselfUntilThen() {
        let waiting = WalkieWords(items: [said("1", answer), asked("u", "¿Y lo otro?")], working: true)
        #expect(waiting.asked?.text == "¿Y lo otro?")
        #expect(!waiting.isAnswered)
        let answered = WalkieWords(items: [said("1", answer), asked("u", "¿Y lo otro?"), said("2", "Ya.")], working: false)
        #expect(answered.asked?.id == "u" && answered.isAnswered)
        // Waiting its turn while the agent works: it's yours already.
        let queued = WalkieWords(items: [asked("u", "¿Y lo otro?"), said("2", "Ya.")], queued: [.init(id: "q", text: "Una cosa más", mine: true)], working: true)
        #expect(queued.asked?.id == "q" && !queued.isAnswered)
        #expect(queued.main?.id == "2")
        #expect(WalkieWords(items: [said("1", "Hola.")], working: false).isAnswered)
    }

    @Test func theWatchAsksForWhatWasSaid() {
        let message = WatchMessage.words(sessionId: "s1", confirming: ["r1", "r2"])
        #expect(WatchMessage(dictionary: message.dictionary) == message)
        #expect(message.pushTap == nil)
        let words = WalkieWords(items: [said("1", "Listo.")], working: true)
        #expect(WatchReply(dictionary: WatchReply.words(words).dictionary) == .words(words))
        #expect(WatchReply(dictionary: WatchReply.done(sessionId: "s1").dictionary) == .done(sessionId: "s1"))
        let older = WatchMessage.olderWords(sessionId: "s1", before: 40)
        #expect(WatchMessage(dictionary: older.dictionary) == older)
        #expect(WatchMessage(dictionary: ["action": "olderWords", "sessionId": "s1"]) == nil)
        let trace = WatchMessage.trace(["0.1 say 3 pieces", "2.0 interrupted at 0.1 of 1"])
        #expect(WatchMessage(dictionary: trace.dictionary) == trace && trace.pushTap == nil)
    }

    // MARK: Going back with the finger

    @Test func theCardOpensWhereTheAnswerStarts() {
        // Yours and its answer right below: from yours.
        #expect(WalkieWords(items: [said("1", answer), asked("u", "¿Y lo otro?"), said("2", "Ya.")], working: false).anchorId == "u")
        // A few notes first: from the answer.
        #expect(WalkieWords(items: [asked("u", "¿Y?"), said("1", "Reviso."), said("2", "Ya casi."), said("3", answer)], working: false).anchorId == "3")
        // Not answered yet: from yours.
        #expect(WalkieWords(items: [said("1", answer), asked("u", "¿Y lo otro?")], working: true).anchorId == "u")
        #expect(WalkieWords(items: [said("1", answer), said("2", "Nada más.")], working: false).anchorId == "1")
    }

    @Test func whatWasLoadedStaysAsNewMessagesPushItOut() {
        func lines(_ seqs: ClosedRange<Int>) -> [WalkieWords.Line] { seqs.map { .init(id: "\($0)", text: "Mensaje \($0)", mine: false, seq: $0) } }
        let queued = WalkieWords.Line(id: "q", text: "Una cosa más", mine: true)
        // 1–4 were loaded with the finger; 5–8 came with the card, with one of yours waiting.
        var thread = WalkieWords.thread(lines(1...8) + [queued], updatedWith: lines(7...10))
        #expect(thread.map(\.id) == (1...10).map(String.init))
        // Older ones go before, once each.
        thread = WalkieWords.thread(lines(5...8), withOlder: lines(1...5))
        #expect(thread.map(\.id) == (1...8).map(String.init))
        // Too long without looking: what's in between isn't here, so it starts over rather than skip it.
        #expect(WalkieWords.thread(lines(1...4), updatedWith: lines(20...22)).map(\.id) == ["20", "21", "22"])
    }

    // MARK: Reading answers aloud

    @Test func eachNewMessageIsReadInOrderButNotWhatWasThereWhenYouLooked() {
        var heard = WalkieHeard()
        let first = WalkieWords(items: [said("1", "Hola.")], working: false)
        #expect(heard.arrived(first, in: "s").isEmpty)
        #expect(heard.arrived(first, in: "s").isEmpty)
        // On the way: read as soon as it isn't being written any more.
        let writing = WalkieWords(items: [said("1", "Hola."), said("2", "Voy a rev")], working: true)
        #expect(heard.arrived(writing, in: "s").isEmpty)
        let more = WalkieWords(items: [said("1", "Hola."), said("2", "Voy a revisar."), said("3", "Ya casi.")], working: true)
        #expect(heard.arrived(more, in: "s").map(\.id) == ["2"])
        #expect(heard.arrived(more, in: "s").map(\.id) == ["3"])
        let done = WalkieWords(items: [said("1", "Hola."), said("2", "Voy a revisar."), said("3", "Ya casi."), said("4", "Listo."), said("5", "Nada más.")], working: false)
        #expect(heard.arrived(done, in: "s").map(\.id) == ["4", "5"])
        #expect(heard.arrived(done, in: "s").isEmpty)
        // The same message under the id it's stored with.
        #expect(heard.arrived(WalkieWords(items: [said("4b", "Listo."), said("5", "Nada más.")], working: false), in: "s").isEmpty)
    }

    @Test func theAnswerToWhatYouSaidIsReadEvenIfYouLookedAway() {
        var heard = WalkieHeard()
        let before = WalkieWords(items: [said("1", "Hola.")], working: false)
        _ = heard.arrived(before, in: "s")
        heard.sent(to: "s", words: before)
        #expect(heard.isWaiting(in: "s"))
        // Not transcribed yet: the same as before.
        #expect(heard.arrived(before, in: "s").isEmpty)
        heard.startOver()
        let answered = WalkieWords(items: [said("1", "Hola."), asked("u", "¿Ya?"), said("2", "Ya.")], working: false)
        #expect(heard.arrived(answered, in: "s").map(\.id) == ["2"])
        #expect(!heard.isWaiting(in: "s"))
        // Another conversation, first seen after looking away: nothing to read.
        #expect(heard.arrived(answered, in: "other").isEmpty)
    }

    /// Manny, Dec 2026: he gives an instruction in a meeting and closes the app; it must not start talking,
    /// not even when he opens it again.
    @Test func closingTheAppOwesYouNothingAloud() {
        var heard = WalkieHeard()
        let before = WalkieWords(items: [said("1", "Hola.")], working: false)
        _ = heard.arrived(before, in: "s")
        heard.sent(to: "s", words: before)
        heard.closed()
        #expect(!heard.isWaiting(in: "s"))
        let answered = WalkieWords(items: [said("1", "Hola."), asked("u", "¿Ya?"), said("2", "Ya.")], working: false)
        #expect(heard.arrived(answered, in: "s").isEmpty)
        // Open again, what arrives from then on is news.
        let more = WalkieWords(items: [said("2", "Ya."), said("3", "Otra cosa.")], working: false)
        #expect(heard.arrived(more, in: "s").map(\.id) == ["3"])
    }

    /// Manny, Dec 2026: what an agent says only for the record (a child's report) isn't read to him.
    @Test func whatIsOnlyForTheRecordIsNeverReadByItself() {
        var heard = WalkieHeard()
        _ = heard.arrived(WalkieWords(items: [said("1", "Hola.")], working: false), in: "s")
        let words = WalkieWords(items: [said("1", "Hola."), said("2", "Ya terminó todo."), said("n", "<fyi>\nLa hija sigue.")], working: false)
        #expect(heard.arrived(words, in: "s").map(\.id) == ["2"])
        // Nor is it the answer the card opens on.
        #expect(words.main?.id == "2")
        #expect(WalkieWords(items: [said("n", "<fyi>\nLa hija sigue.")], working: false).main?.id == "n")
    }

    @Test func readsFromALineDown() {
        let thread = WalkieWords(items: [said("1", "Hola."), asked("u", "¿Ya?"), said("n", "<fyi>\nLa hija sigue."), said("2", "Ya.")], working: false).lines
        #expect(WalkieWords.recap(of: thread, from: "1").map(\.id) == ["1", "2"])
        #expect(WalkieWords.recap(of: thread, from: "u").map(\.id) == ["2"])
        #expect(WalkieWords.recap(of: thread, from: "n").map(\.id) == ["n", "2"])
    }

    // MARK: Nothing said is lost

    private let hour = Date(timeIntervalSince1970: 1_794_672_000)

    private func outbox(_ folder: URL) throws -> WalkieOutbox { try WalkieOutbox(folder: folder) }

    private func record(_ outbox: WalkieOutbox, seconds: Double = 1, session: String = "s1", at date: Date) throws -> WalkieRecording {
        let recording = try #require(WalkieRecording(sessionId: session, startedAt: date))
        let writer = try outbox.start(recording)
        try writer.append([Float](repeating: 0.1, count: Int(seconds * Double(Oido.sampleRate))))
        try outbox.finish(recording, writer: writer)
        return recording
    }

    @Test func aRecordingStaysUntilItsMessageIsInTheConversation() throws {
        let folder = try folder()
        let box = try outbox(folder)
        let recording = try record(box, at: hour)
        #expect(box.toSend(now: hour) == [recording])
        // The iPhone has it: that's not the conversation yet.
        box.handedOver(recording, at: hour)
        #expect(box.toSend(now: hour.addingTimeInterval(60)).isEmpty)
        #expect(try outbox(folder).items.map(\.recording) == [recording])
        #expect(FileManager.default.fileExists(atPath: box.url(recording).path))
        #expect(box.unconfirmed(in: "s1") == [recording.id] && box.unconfirmed(in: "s2").isEmpty)
        box.arrived([recording.id])
        #expect(box.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: box.url(recording).path))
    }

    @Test func oneThatNeverShowsUpGoesAgainByItself() throws {
        let box = try outbox(try folder())
        let recording = try record(box, at: hour)
        box.handedOver(recording, at: hour)
        #expect(!box.isLate(recording, now: hour.addingTimeInterval(60)))
        #expect(box.isLate(recording, now: hour.addingTimeInterval(200)))
        #expect(box.toSend(now: hour.addingTimeInterval(11 * 60)) == [recording])
        // Or at once, by hand.
        box.handedOver(recording, at: hour.addingTimeInterval(11 * 60))
        box.sendAgain(recording)
        #expect(box.toSend(now: hour.addingTimeInterval(11 * 60 + 1)) == [recording])
        box.discard(recording)
        #expect(box.items.isEmpty)
    }

    /// A second of noise nobody can understand never becomes a message: it isn't sent every ten minutes for ever.
    @Test func afterAFewTimesItWaitsForYou() throws {
        let box = try outbox(try folder())
        let recording = try record(box, at: hour)
        var now = hour
        for _ in 0..<3 {
            #expect(box.toSend(now: now) == [recording])
            box.handedOver(recording, at: now)
            now += 11 * 60
        }
        #expect(box.toSend(now: now).isEmpty)
        // Still here, and said so.
        #expect(box.items.count == 1 && box.isLate(recording, now: now))
        box.sendAgain(recording)
        #expect(box.toSend(now: now) == [recording])
    }

    @Test func whatYouWereSayingWhenTheAppClosedIsRecovered() throws {
        let folder = try folder()
        let recording = try #require(WalkieRecording(sessionId: "s1", startedAt: hour))
        do {
            let box = try outbox(folder)
            let writer = try box.start(recording)
            try writer.append([Float](repeating: 0.1, count: 3 * Oido.sampleRate))
            // The app is closed here: nothing finishes the file.
            withExtendedLifetime(writer) {}
        }
        let box = try outbox(folder)
        box.recover()
        let item = try #require(box.items.first)
        #expect(item.recording == recording)
        // Cut short, so it asks before sending.
        #expect(item.isHeld && box.toSend(now: hour).isEmpty)
        let audio = try AVAudioFile(forReading: box.url(recording))
        #expect(abs(Double(audio.length) / audio.processingFormat.sampleRate - 3) < 0.3)
        box.sendAgain(recording)
        #expect(box.toSend(now: hour) == [recording])
        // Next launch: nothing left over to recover twice.
        let again = try outbox(folder)
        again.recover()
        #expect(again.items.count == 1)
    }

    @Test func aRecordingThatWasDiscardedOrTooShortLeavesNothing() throws {
        let folder = try folder()
        let box = try outbox(folder)
        let recording = try #require(WalkieRecording(sessionId: "s1", startedAt: hour))
        let writer = try box.start(recording)
        try writer.append([0.1, 0.2])
        box.abandon(recording, writer: writer)
        box.recover()
        #expect(box.items.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("walkie") }.isEmpty)
    }

    // MARK: The button

    @Test func holdingTalksAndLettingGoSends() {
        var button = WalkieButton()
        #expect(button.pressed(at: 10) == .start)
        #expect(button.isTalking)
        #expect(button.released(at: 12) == .send)
        #expect(!button.isTalking)
    }

    @Test func aTapTalksHandsFreeUntilTheNextOne() {
        var button = WalkieButton()
        #expect(button.pressed(at: 10) == .start)
        #expect(button.released(at: 10.2) == nil)
        #expect(button.isTalking && button.isHandsFree)
        #expect(button.pressed(at: 40) == .send)
        // Letting go of the press that sent doesn't start or send anything.
        #expect(button.released(at: 40.1) == nil)
        #expect(!button.isTalking && !button.isHandsFree)
        #expect(button.pressed(at: 50) == .start)
    }

    @Test func theActionButtonStartsAndSends() {
        var button = WalkieButton()
        #expect(button.toggled() == .start)
        #expect(button.isHandsFree)
        #expect(button.toggled() == .send)
        #expect(!button.isTalking)
    }

    /// Manny, Dec 2026: a message arrived while he talked, the system took the touch away and half of what
    /// he was saying was sent, with the rest as another message.
    @Test func aTouchTheSystemTakesAwayKeepsTheMicrophoneOn() {
        var button = WalkieButton()
        #expect(button.pressed(at: 10) == .start)
        button.touchLost(at: 14)
        #expect(button.isTalking && button.isHandsFree)
        // The finger never moved: the same touch, seen again.
        #expect(button.pressed(at: 14.2) == nil)
        #expect(button.isTalking && !button.isHandsFree)
        #expect(button.released(at: 20) == .send)

        // Taken away for good: a tap sends it, as in hands-free.
        #expect(button.pressed(at: 30) == .start)
        button.touchLost(at: 33)
        #expect(button.pressed(at: 40) == .send)
        #expect(!button.isTalking)
    }

    /// Manny, Dec 2026: slide up to cancel, but never because the finger moved a little.
    @Test func slidingAllTheWayUpAndLettingGoCancels() {
        var button = WalkieButton()
        _ = button.pressed(at: 10)
        button.moved(up: 0.3)
        #expect(!button.willCancel)
        #expect(button.cancelProgress > 0.5 && button.cancelProgress < 1)
        button.moved(up: WalkieButton.cancelShare)
        #expect(button.willCancel && button.cancelProgress == 1)
        // A tremble at the edge doesn't flicker; coming back down does undo it.
        button.moved(up: WalkieButton.cancelShare - 0.05)
        #expect(button.willCancel)
        button.moved(up: 0.2)
        #expect(!button.willCancel)
        button.moved(up: 0.8)
        #expect(button.released(at: 14) == .cancel)
        #expect(!button.isTalking && !button.willCancel)

        // Letting go on the button, or a little above it, sends.
        _ = button.pressed(at: 20)
        button.moved(up: 0.25)
        #expect(button.released(at: 24) == .send)
        // Hands-free, or with the touch taken away up there, nothing is cancelled.
        _ = button.pressed(at: 30)
        button.moved(up: 0.8)
        button.touchLost(at: 32)
        #expect(button.isTalking && !button.willCancel)
        #expect(button.pressed(at: 40) == .send)
        button.moved(up: 0.8)
        #expect(!button.willCancel)
    }

    @Test func aCancelledMessageLeavesTheButtonReady() {
        var button = WalkieButton()
        _ = button.pressed(at: 10)
        button.reset()
        #expect(button.released(at: 12) == nil)
        #expect(button.pressed(at: 13) == .start)
    }

    @Test func pickingOnTheWatchAsksThePhone() {
        let message = WatchMessage.walkieTarget(sessionId: "s1")
        #expect(WatchMessage(dictionary: message.dictionary) == message)
        #expect(message.pushTap == nil)
        #expect(WatchMessage(dictionary: ["action": "walkieTarget"]) == nil)
    }

    // MARK: The recording

    @Test func aRecordingsNameSaysWhenAndForWhom() throws {
        let recording = try #require(WalkieRecording(sessionId: "cmabc_1-2", startedAt: Date(timeIntervalSince1970: 1_794_672_000.1234)))
        #expect(WalkieRecording(fileName: recording.fileName) == recording)
        #expect(WalkieRecording(metadata: recording.metadata) == recording)
        // Neither kind of file from the watch is taken for the other.
        #expect(OidoWatchRecording(metadata: recording.metadata) == nil)
        #expect(OidoWatchRecording(fileName: recording.fileName) == nil)
        #expect(WalkieRecording(metadata: OidoWatchRecording(startedAt: .now, final: true).metadata) == nil)
    }

    @Test(arguments: ["", "../x", "a/b", "-json", "a b", String(repeating: "a", count: 129)])
    func onlyASessionIdCanNameARecording(_ id: String) {
        #expect(WalkieRecording(sessionId: id, startedAt: .now) == nil)
        #expect(WalkieRecording(fileName: "walkie_1_\(UUID().uuidString.lowercased())_\(id).m4a") == nil)
    }

    @Test func itIsQueuedForTheMacAsItIsAheadOfWhatOidoHeard() throws {
        let spool = try OidoSpool(directory: try folder().appending(path: "spool"))
        let heard = try spool.put(OidoChunk(clientChunkId: "a", deviceId: "mac", source: "s", startedAt: Date(timeIntervalSince1970: 10),
                                            samples: [0], speechMap: [[0, 0, 1]], final: false)) { _, url in try Data([1]).write(to: url) }
        let file = try folder().appending(path: "said.m4a")
        try Data([7, 8, 9]).write(to: file)
        let recording = try #require(WalkieRecording(sessionId: "s1", startedAt: Date(timeIntervalSince1970: 50)))
        let queued = try spool.put(recording, audio: file, durationSeconds: 3)
        #expect(spool.pending() == [queued, heard])
        let manifest = try spool.manifest(at: queued)
        #expect(manifest.mode == "walkie" && manifest.sessionId == "s1" && manifest.clientChunkId == recording.id)
        #expect(manifest.sizeBytes == 3 && manifest.deviceId == "reloj" && manifest.durationS == 3)
        #expect(try Data(contentsOf: spool.audioURL(for: manifest)) == Data([7, 8, 9]))
        let keys = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: queued)) as? [String: Any])
        #expect(keys["session_id"] as? String == "s1")
        // What Oído hears still goes without it.
        #expect(try spool.manifest(at: heard).sessionId == nil)
    }

    @Test func queuingTheSameRecordingTwiceKeepsOne() throws {
        let spool = try OidoSpool(directory: try folder().appending(path: "spool"))
        let recording = try #require(WalkieRecording(sessionId: "s1", startedAt: .now))
        for _ in 0..<2 {
            let file = try folder().appending(path: "said.m4a")
            try Data([1]).write(to: file)
            try spool.put(recording, audio: file, durationSeconds: 1)
        }
        #expect(spool.count == 1)
    }
}

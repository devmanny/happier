import Foundation
import Testing
@testable import HappierKit

/// The walkie-talkie: one conversation of the account receives what's said while holding the
/// watch's button.
struct WalkieTalkieTests {
    private func session(_ id: String, title: String, updated: Double, archived: Bool = false) throws -> Session {
        let metadata = String(decoding: try JSONValue.object(["flavor": "claude", "summary": ["text": .string(title), "updatedAt": 1]]).encoded(), as: UTF8.self)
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
    }

    // MARK: What was said there

    private func said(_ id: String, _ text: String, thinking: Bool = false) -> ChatItem {
        .agentText(AgentText(id: id, text: text, isThinking: thinking, createdAt: .now))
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

    @Test func theWatchAsksForWhatWasSaid() {
        let message = WatchMessage.words(sessionId: "s1")
        #expect(WatchMessage(dictionary: message.dictionary) == message)
        #expect(message.pushTap == nil)
        let words = WalkieWords(items: [said("1", "Listo.")], working: true)
        #expect(WatchReply(dictionary: WatchReply.words(words).dictionary) == .words(words))
        #expect(WatchReply(dictionary: WatchReply.done(sessionId: "s1").dictionary) == .done(sessionId: "s1"))
    }

    // MARK: Reading answers aloud

    @Test func newAnswersAreReadButNotWhatWasThereWhenYouLooked() {
        var heard = WalkieHeard()
        let first = WalkieWords(items: [said("1", "Hola.")], working: false)
        #expect(heard.arrived(first, in: "s") == nil)
        #expect(heard.arrived(first, in: "s") == nil)
        // Still working: what it says on the way isn't the answer yet.
        #expect(heard.arrived(WalkieWords(items: [said("1", "Hola."), said("2", "Voy.")], working: true), in: "s") == nil)
        let done = WalkieWords(items: [said("1", "Hola."), said("2", "Voy."), said("3", "Listo.")], working: false)
        #expect(heard.arrived(done, in: "s")?.id == "3")
        #expect(heard.arrived(done, in: "s") == nil)
    }

    @Test func theAnswerToWhatYouSaidIsReadEvenIfYouLookedAway() {
        var heard = WalkieHeard()
        let before = WalkieWords(items: [said("1", "Hola.")], working: false)
        _ = heard.arrived(before, in: "s")
        heard.sent(to: "s", words: before)
        #expect(heard.isWaiting(in: "s"))
        // Not transcribed yet: the same as before.
        #expect(heard.arrived(before, in: "s") == nil)
        heard.startOver()
        let answered = WalkieWords(items: [said("1", "Hola."), asked("u", "¿Ya?"), said("2", "Ya.")], working: false)
        #expect(heard.arrived(answered, in: "s")?.id == "2")
        #expect(!heard.isWaiting(in: "s"))
        // Another conversation, first seen after looking away: nothing to read.
        #expect(heard.arrived(answered, in: "other") == nil)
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

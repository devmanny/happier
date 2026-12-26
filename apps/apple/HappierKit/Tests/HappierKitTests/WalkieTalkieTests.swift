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

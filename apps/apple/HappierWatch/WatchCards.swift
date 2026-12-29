import HappierKit
import os
import SwiftUI
import WatchKit

/// The conversations as cards: which one is on screen, what was said lately in each (asked of the
/// iPhone while its card shows) and the answers read aloud as they arrive.
@MainActor
@Observable
final class WatchCards {
    static let shared = WatchCards()

    struct Saying: Equatable {
        let recordingId: String
        let seconds: Double
        let askedBefore: String?
    }

    private static let wordsKey = "walkie.words"
    private static let readsKey = "walkie.readsAnswers"

    private(set) var cards: [WalkieContext.Choice] = []
    /// The card on screen; it hears you.
    private(set) var selectedId: String?
    private(set) var words: [String: WalkieWords] = [:]
    /// What you just said in each conversation, until its message shows up there: how long it was, and
    /// your last message from before.
    private(set) var saying: [String: Saying] = [:]
    /// The conversation on the card: the latest messages, and before them the ones the finger loaded.
    private(set) var thread: [WalkieWords.Line] = []
    /// Where what's before `thread` goes on; nil at its beginning.
    private(set) var olderFrom: Int?
    private(set) var isLoadingOlder = false
    /// The speaker is crossed out and a message was touched: say why it's silent.
    private(set) var showsMuted = false
    /// The list is to be shown: opened from outside, to choose whom to talk to.
    var asksWhom = false
    /// Why the card on screen couldn't be brought up to date.
    private(set) var problem: String?
    /// Read each new message aloud as it arrives, one after another. Off (the speaker crossed out), the
    /// watch never talks unless a message is touched.
    var readsAnswers: Bool {
        didSet { UserDefaults.standard.set(readsAnswers, forKey: Self.readsKey) }
    }
    /// The wrist is down and the screen dimmed: the app leaving the screen then isn't you closing it.
    @ObservationIgnored var isDimmed = false

    @ObservationIgnored private var heard = WalkieHeard()
    /// Opened from its notification: read once it's here.
    @ObservationIgnored private var toRead: String?
    @ObservationIgnored private var target: String?
    @ObservationIgnored private var aiming: Task<Void, Never>?
    /// You already turned the crown or opened the list since the app came to the front: the cards stay
    /// where they are. Until then, the phone may still be catching up and its order is the good one.
    @ObservationIgnored private var keepsPlaces = false

    private var phone: PhoneLink { .shared }

    private init() {
        readsAnswers = UserDefaults.standard.object(forKey: Self.readsKey) as? Bool ?? true
        if let data = UserDefaults.standard.data(forKey: Self.wordsKey), let saved = try? JSONDecoder().decode([String: WalkieWords].self, from: data) {
            words = saved
        }
        arrange()
        startThread()
    }

    var selected: WalkieContext.Choice? { cards.first { $0.sessionId == selectedId } }
    var index: Int { cards.firstIndex { $0.sessionId == selectedId } ?? 0 }
    var selectedWords: WalkieWords? { selectedId.flatMap { words[$0] } }

    private func startThread() {
        thread = selectedWords?.lines ?? []
        olderFrom = selectedWords?.olderFrom
        isLoadingOlder = false
    }

    /// The finger reached the oldest one here.
    func loadOlder() async {
        guard let sessionId = selectedId, let from = olderFrom, !isLoadingOlder else { return }
        isLoadingOlder = true
        let reply = await phone.send(.olderWords(sessionId: sessionId, before: from))
        guard sessionId == selectedId else { return }
        isLoadingOlder = false
        guard case .words(let older) = reply else { return }
        thread = WalkieWords.thread(thread, withOlder: older.lines)
        // Never the same place twice.
        olderFrom = older.olderFrom.flatMap { $0 < from ? $0 : nil }
    }

    /// A message was touched: read it, or stop.
    func touched(_ line: WalkieWords.Line) {
        guard let words = selectedWords, canRead() else { return }
        WatchVoice.shared.toggle(line, in: words)
    }

    /// A message was held: read it and what the agent said after it, to catch up.
    func held(_ line: WalkieWords.Line) {
        guard let words = selectedWords, canRead() else { return }
        WKInterfaceDevice.current().play(.click)
        WatchVoice.shared.speak(WalkieWords.recap(of: thread, from: line.id), in: words)
    }

    /// Never with the speaker crossed out: it says why it's silent.
    private func canRead() -> Bool {
        guard !readsAnswers else { return true }
        showsMuted = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            showsMuted = false
        }
        return false
    }

    /// The app is in front again: the most recent conversations first, and what's there isn't news.
    func appBecameActive() {
        heard.startOver()
        keepsPlaces = false
        arrange()
        startThread()
    }

    /// The Action button, the complication, Siri: the list, and not the microphone, because from outside you
    /// can't tell which conversation would hear you (Manny, Dec 2026). What's being said already goes.
    func calledFromOutside() {
        if WatchWalkie.shared.isBusy { WatchWalkie.shared.toggle(for: selectedId) } else { asksWhom = true }
    }

    /// The list is open: nothing moves under your finger, once what the phone had left for the watch is in.
    func listAppeared() {
        Task {
            try? await Task.sleep(for: .seconds(1))
            keepsPlaces = true
        }
    }

    /// It left the screen. Closed by hand, it stops talking at once and doesn't start again by itself: you
    /// may be in a meeting. With the wrist down (watchOS goes back to the clock after a while) it goes on.
    func appLeftTheScreen() {
        guard !isDimmed else { return }
        appWasLeft("left the screen")
    }

    func appWasLeft(_ why: String) {
        heard.closed()
        toRead = nil
        WatchVoice.shared.stop(why)
    }

    /// The speaker: silent, now and from now on; or reading, starting with what's on screen.
    func toggleReading() {
        readsAnswers.toggle()
        if readsAnswers {
            if let words = selectedWords, let main = words.main { WatchVoice.shared.speak(main, in: words) }
        } else {
            WatchVoice.shared.stop("speaker off")
        }
        WKInterfaceDevice.current().play(.click)
    }

    /// The iPhone left a new summary: the cards on screen keep their place.
    func contextChanged() {
        // Not under your finger: when you finish talking.
        if !WatchWalkie.shared.isBusy { arrange() }
    }

    private func arrange() {
        let before = selectedId
        cards = WalkieContext.arranged(phone.walkie?.choices ?? [], after: keepsPlaces ? cards : [])
        // The receiver was changed on another device.
        let receiver = phone.walkie?.targetId
        if receiver != target, aiming == nil {
            target = receiver
            if let receiver { selectedId = receiver }
        }
        if !cards.contains(where: { $0.sessionId == selectedId }) { selectedId = receiver ?? cards.first?.sessionId }
        if selectedId != before { startThread() }
    }

    /// The crown, a swipe or the list: shown now, and the receiver on every device once it stays.
    func select(_ sessionId: String, byHand: Bool = true) {
        guard sessionId != selectedId, cards.contains(where: { $0.sessionId == sessionId }) else { return }
        WatchVoice.shared.stop("another conversation")
        if byHand { keepsPlaces = true }
        problem = nil
        selectedId = sessionId
        startThread()
        aiming?.cancel()
        aiming = Task {
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            aim()
        }
    }

    /// The card on screen is who hears you.
    private func aim() {
        aiming?.cancel()
        aiming = nil
        guard let selectedId else { return }
        target = selectedId
        phone.aimWalkie(at: selectedId)
    }

    /// About to talk: to the card on screen. Its answer will be read.
    func receiverForTalking() -> String? {
        aim()
        return selectedId
    }

    func said(_ recording: WalkieRecording, seconds: Double) {
        let known = words[recording.sessionId]
        heard.sent(to: recording.sessionId, words: known)
        saying[recording.sessionId] = Saying(recordingId: recording.id, seconds: seconds, askedBefore: known?.asked?.id)
    }

    /// A new conversation about `task`, started by the iPhone where its New Session last did. It comes back
    /// as the receiver, so its card is the one on screen, and its answer is read. What went wrong, if it did.
    func startConversation(about task: String) async -> String? {
        switch await phone.send(.newSession(text: task)) {
        case .done(let sessionId):
            if let sessionId { heard.sent(to: sessionId, words: nil) }
            return nil
        case .words: return nil
        case .failed(let reason): return reason
        }
    }

    /// Its notification was tapped.
    func open(_ sessionId: String) {
        toRead = sessionId
        if sessionId == selectedId { Task { await refresh(sessionId) } } else { select(sessionId, byHand: false) }
    }

    /// Keeps the card on screen up to date while the app is in front.
    func follow(_ sessionId: String) async {
        // Passing by on the crown.
        try? await Task.sleep(for: .seconds(0.3))
        while !Task.isCancelled {
            // While you talk nothing changes, sounds or taps.
            if !WatchWalkie.shared.isBusy {
                await refresh(sessionId)
                await confirmOthers(than: sessionId)
                WatchWalkie.shared.sendWaiting()
            }
            let soon = WatchVoice.shared.isOn || words[sessionId]?.working == true || heard.isWaiting(in: sessionId) || saying[sessionId] != nil || WatchWalkie.shared.isBusy
            try? await Task.sleep(for: .seconds(soon ? 5 : 25))
        }
    }

    func refresh(_ sessionId: String) async {
        let reply = await phone.send(.words(sessionId: sessionId, confirming: WatchWalkie.shared.unconfirmed(in: sessionId)))
        guard case .words(let new) = reply else {
            if case .failed(let reason) = reply, sessionId == selectedId { problem = reason }
            return
        }
        WatchWalkie.shared.arrived(new.arrived ?? [])
        // Started talking meanwhile: next time.
        guard !WatchWalkie.shared.isBusy else { return }
        words[sessionId] = new
        save()
        if let said = saying[sessionId], new.asked?.id != said.askedBefore || new.arrived?.contains(said.recordingId) == true { saying[sessionId] = nil }
        let fresh = heard.arrived(new, in: sessionId)
        guard sessionId == selectedId else { return }
        problem = nil
        let updated = WalkieWords.thread(thread, updatedWith: new.lines)
        // Started over: what was loaded before isn't there any more.
        if updated.first?.id == new.lines.first?.id { olderFrom = new.olderFrom }
        thread = updated
        if toRead == sessionId {
            toRead = nil
            if readsAnswers, !WatchEar.shared.isOn, let main = new.main { WatchVoice.shared.speak(main, in: new) }
        } else if !fresh.isEmpty {
            // In a meeting (Oído is on) it only taps the wrist.
            if readsAnswers, !WatchEar.shared.isOn { WatchVoice.shared.add(fresh, in: new) } else { WKInterfaceDevice.current().play(.notification) }
        }
    }

    /// What you said in other conversations: whether it's there yet.
    private func confirmOthers(than sessionId: String) async {
        let others = Set(WatchWalkie.shared.waiting.filter { $0.handedOverAt != nil }.map(\.recording.sessionId)).subtracting([sessionId])
        for other in others.prefix(3) {
            guard case .words(let new) = await phone.send(.words(sessionId: other, confirming: WatchWalkie.shared.unconfirmed(in: other))) else { continue }
            WatchWalkie.shared.arrived(new.arrived ?? [])
            if new.arrived?.contains(saying[other]?.recordingId ?? "") == true { saying[other] = nil }
        }
    }

    private func save() {
        let shown = Set(cards.map(\.sessionId))
        words = words.filter { shown.contains($0.key) }
        UserDefaults.standard.set(try? JSONEncoder().encode(words), forKey: Self.wordsKey)
    }
}

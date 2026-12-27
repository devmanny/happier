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
    private static let wordsKey = "walkie.words"
    private static let readsKey = "walkie.readsAnswers"

    private(set) var cards: [WalkieContext.Choice] = []
    /// The card on screen; it hears you.
    private(set) var selectedId: String?
    private(set) var words: [String: WalkieWords] = [:]
    /// Why the card on screen couldn't be brought up to date.
    private(set) var problem: String?
    /// Read answers aloud as they arrive, with the app open.
    var readsAnswers: Bool {
        didSet { UserDefaults.standard.set(readsAnswers, forKey: Self.readsKey) }
    }

    @ObservationIgnored private var heard = WalkieHeard()
    /// Opened from its notification: read once it's here.
    @ObservationIgnored private var toRead: String?
    @ObservationIgnored private var target: String?
    @ObservationIgnored private var aiming: Task<Void, Never>?

    private var phone: PhoneLink { .shared }

    private init() {
        readsAnswers = UserDefaults.standard.object(forKey: Self.readsKey) as? Bool ?? true
        if let data = UserDefaults.standard.data(forKey: Self.wordsKey), let saved = try? JSONDecoder().decode([String: WalkieWords].self, from: data) {
            words = saved
        }
        arrange(afterThoseShown: false)
    }

    var selected: WalkieContext.Choice? { cards.first { $0.sessionId == selectedId } }
    var index: Int { cards.firstIndex { $0.sessionId == selectedId } ?? 0 }
    var selectedWords: WalkieWords? { selectedId.flatMap { words[$0] } }

    /// The app is in front again: the most recent conversations first, and what's there isn't news.
    func appBecameActive() {
        heard.startOver()
        arrange(afterThoseShown: false)
    }

    /// The iPhone left a new summary: the cards on screen keep their place.
    func contextChanged() { arrange(afterThoseShown: true) }

    private func arrange(afterThoseShown: Bool) {
        cards = WalkieContext.arranged(phone.walkie?.choices ?? [], after: afterThoseShown ? cards : [])
        // The receiver was changed on another device.
        let receiver = phone.walkie?.targetId
        if receiver != target, aiming == nil {
            target = receiver
            if let receiver { selectedId = receiver }
        }
        if !cards.contains(where: { $0.sessionId == selectedId }) { selectedId = receiver ?? cards.first?.sessionId }
    }

    /// The crown, a swipe or the list: shown now, and the receiver on every device once it stays.
    func select(_ sessionId: String) {
        guard sessionId != selectedId, cards.contains(where: { $0.sessionId == sessionId }) else { return }
        WatchVoice.shared.stop()
        problem = nil
        selectedId = sessionId
        aiming?.cancel()
        aiming = Task {
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            aim()
        }
    }

    func step(_ delta: Int) {
        let next = index + delta
        if cards.indices.contains(next) { select(cards[next].sessionId) }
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

    func said(to sessionId: String) { heard.sent(to: sessionId, words: words[sessionId]) }

    /// Its notification was tapped.
    func open(_ sessionId: String) {
        toRead = sessionId
        if sessionId == selectedId { Task { await refresh(sessionId) } } else { select(sessionId) }
    }

    /// Keeps the card on screen up to date while the app is in front.
    func follow(_ sessionId: String) async {
        // Passing by on the crown.
        try? await Task.sleep(for: .seconds(0.3))
        while !Task.isCancelled {
            await refresh(sessionId)
            let soon = words[sessionId]?.working == true || heard.isWaiting(in: sessionId)
            try? await Task.sleep(for: .seconds(soon ? 5 : 25))
        }
    }

    func refresh(_ sessionId: String) async {
        let reply = await phone.send(.words(sessionId: sessionId))
        guard case .words(let new) = reply else {
            if case .failed(let reason) = reply, sessionId == selectedId { problem = reason }
            return
        }
        words[sessionId] = new
        save()
        let answer = heard.arrived(new, in: sessionId)
        guard sessionId == selectedId else { return }
        problem = nil
        if toRead == sessionId {
            toRead = nil
            if let main = new.main { WatchVoice.shared.speak(main, in: new) }
        } else if let answer {
            WKInterfaceDevice.current().play(.notification)
            // In a meeting (Oído is on) it only taps the wrist.
            if readsAnswers, !WatchEar.shared.isOn { WatchVoice.shared.speak(answer, in: new) }
        }
    }

    private func save() {
        let shown = Set(cards.map(\.sessionId))
        words = words.filter { shown.contains($0.key) }
        UserDefaults.standard.set(try? JSONEncoder().encode(words), forKey: Self.wordsKey)
    }
}

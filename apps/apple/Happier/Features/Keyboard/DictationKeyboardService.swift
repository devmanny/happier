#if os(iOS)
import AVFoundation
import HappierKit
import os
import SwiftUI
import UIKit

/// The app's side of the dictation keyboard. A keyboard can't use the microphone, so the keyboard
/// opens the app (`happier-native://keyboard-dictation`), which turns the microphone on and keeps it
/// on in the background for `standbyDuration`. Meanwhile the keyboard starts
/// and stops takes by command, without leaving the app in use, and types the text published here.
/// Takes are ordinary `Dictation` takes (Whisper, else Apple's engine), on the app's one microphone.
/// What's said to the AI in a take is what message to write, or what to change in the one in the
/// field: a Mac writes it, and that's what the keyboard types.
@MainActor
@Observable
final class DictationKeyboardService {
    /// How long the microphone stays on after the last take.
    static let standbyDuration: TimeInterval = 5 * 60
    /// How often a live app says so (`Status.heartbeat`), and checks whether its standby ran out.
    private static let heartbeatInterval: Duration = .seconds(15)
    private static let log = Logger(subsystem: "dev.happier.apple", category: "keyboard-dictation")
    /// The relay connection, kept with Happier in the background from the first time the AI is
    /// asked until the microphone turns off: a Mac does the writing.
    private static let messageHold = "keyboard-message"
    /// How often the keyboard hears how loud the voice is: a column of its dots each time.
    private static let levelInterval: Duration = .milliseconds(80)

    /// The panel shown over the app while it was opened from the keyboard.
    var showsPanel = false
    private(set) var status = DictationKeyboard.Status()
    let dictation = Dictation()

    @ObservationIgnored private let store: HappierStore
    @ObservationIgnored private let channel = DictationKeyboard.Channel()
    @ObservationIgnored private var commands: DictationKeyboard.Observer?
    @ObservationIgnored private var standby: Microphone.Tap?
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var voice: Task<Void, Never>?
    /// The text in the field the take under way is about.
    @ObservationIgnored private var draft: DictationKeyboard.Draft?
    @ObservationIgnored private var start = KeyboardMicrophoneStart()
    @ObservationIgnored private let panel = DictationKeyboardPanelWindow()
    @ObservationIgnored private var appObservers: [any NSObjectProtocol] = []

    init(store: HappierStore) {
        self.store = store
        // The app's own notices, not a window's phase: that one comes from the main window alone, which can
        // be closed or in another space, and a late "background" in it took the panel away.
        let center = NotificationCenter.default
        appObservers = [
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appBecameActive() }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appEnteredBackground() }
            },
            // The app can count as active a moment before its window does.
            center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self, self.showsPanel { self.panel.show(self) } }
            },
        ]
        guard let channel else {
            Self.log.error("keyboard dictation: the App Group container isn't reachable")
            return
        }
        commands = DictationKeyboard.observe(DictationKeyboard.commandNotification) { [weak self] in
            self?.commandArrived()
        }
        // A status left by an earlier run (the app killed with the microphone on) is stale: the
        // microphone is off now. The take count goes on, so the keyboard never mixes two takes.
        status.take = channel.readStatus()?.take ?? 0
        publish()
    }

    /// Happier went to the background since it was last active.
    private var cameFromBackground = false

    var microphoneOn: Bool { standby != nil }

    private static var inFront: Bool { UIApplication.shared.applicationState == .active }

    /// The keyboard opened Happier: the microphone on, nothing more. The panel sends you back, and the
    /// keyboard starts the take where you're typing.
    func microphoneAsked() {
        if standby != nil {
            extendStandby()
        } else {
            status.error = nil
            follow(start.asked(inFront: Self.inFront))
        }
        if Self.inFront { showPanel() }
    }

    private func showPanel() {
        showsPanel = true
        panel.show(self)
    }

    private func follow(_ step: KeyboardMicrophoneStart.Step) {
        switch step {
        case .wait:
            break
        case .start:
            Task { await turnOnMicrophone() }
        case .retry(let seconds):
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                follow(start.retryDue(inFront: Self.inFront))
            }
        case .giveUp:
            Self.log.error("keyboard dictation: the microphone never started")
            publish()
            let report: JSONValue = ["kind": "keyboardMicrophoneRefused", "error": .string(status.error ?? ""),
                                     "windows": .number(Double(UIApplication.shared.connectedScenes.count))]
            guard let data = try? JSONEncoder().encode(report) else { return }
            Task { await store.saveDeviceDiagnostic(data, kind: .diagnostic, origin: MetricKitReports.origin()) }
        }
    }

    /// Ends the take, typing its last words.
    func finishTake() async {
        guard dictation.isRecording else { return }
        let take = status.take
        status.phase = .finishing
        publish()
        await dictation.finish()
        await heardAll(take)
    }

    /// Back in Happier: a keyboard take still recording was left behind in the app you were typing
    /// in (no stop tapped). It ends here, typing its last words there; left running it would keep
    /// Whisper working and hold the audio, so reading a message aloud wouldn't start.
    private func appBecameActive() {
        // Asked for while Happier slept, or on its way to the front.
        commandArrived()
        let step = start.cameToFront()
        if step == .start { showPanel() }
        follow(step)
        // Only back from the background: on an iPad, Happier's window can stay on screen beside the
        // app being typed in and turn active again as focus moves, while the keyboard's take goes on.
        guard cameFromBackground else { return }
        cameFromBackground = false
        guard dictation.isRecording else { return }
        Self.log.notice("keyboard dictation: back in the app with a take still recording; finishing it")
        Task { await finishTake() }
    }

    /// Happier left the screen: the panel is done, and a take still recording when it comes back
    /// was left behind.
    private func appEnteredBackground() {
        showsPanel = false
        panel.remove()
        cameFromBackground = true
    }

    /// The microphone off now (the panel's button, or the keyboard's).
    func turnOff() {
        if dictation.isRecording { dictation.stop() }
        watch?.cancel()
        heartbeat?.cancel()
        heartbeat = nil
        if let standby {
            self.standby = nil
            Microphone.shared.detach(standby)
            Task { await WhisperRuntime.shared.keepLoadedInBackground(false) }
            Self.log.notice("keyboard dictation: microphone off")
        }
        store.releaseConnectionInBackground(Self.messageHold)
        // A call took the microphone while the AI was being told: nothing gets written.
        if status.kind != nil, !status.final {
            status.text = ""
            status.final = true
        }
        status.phase = .off
        status.standbyUntil = nil
        publish()
    }

    // MARK: Takes

    private func startTake(_ kind: DictationKeyboard.TakeKind? = nil, about draft: DictationKeyboard.Draft? = nil) async {
        guard standby != nil, !dictation.isRecording, status.phase != .writing else { return }
        if kind != nil { store.holdConnectionInBackground(Self.messageHold) }
        self.draft = draft
        status.take += 1
        status.kind = kind
        status.text = ""
        status.asked = nil
        status.final = false
        status.error = nil
        status.phase = .starting
        extendStandby()
        let take = status.take
        await dictation.begin(prefix: "") { [weak self] text in
            guard let self, self.status.take == take, !self.status.final else { return }
            self.status.text = text
            self.publish()
        }
        guard status.take == take else { return }
        guard dictation.isRecording else {
            Self.log.error("keyboard dictation: the take didn't start: \(self.dictation.error ?? "-", privacy: .public)")
            status.error = dictation.error ?? MicrophoneError.unavailable.localizedDescription
            takeEnded()
            return
        }
        status.phase = .recording
        publish()
        watchTake(take)
        followVoice(take)
    }

    /// The keyboard's message went out mid-take: those words are sent. The take ends without its
    /// last words (they went with the message) and a new one starts on the microphone that's still
    /// on, so the next words come from a clean slate.
    private func nextTake() async {
        guard standby != nil else { return publish() }
        if dictation.isRecording { dictation.stop() }
        takeEnded()
        await startTake()
    }

    /// The engine can end a take by itself (an error, the microphone taken): the keyboard hears of it.
    private func watchTake(_ take: Int) {
        watch?.cancel()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.status.take == take else { return }
                if !self.dictation.isRecording {
                    if self.status.phase == .recording {
                        self.status.error = self.dictation.error
                        await self.heardAll(take)
                    }
                    return
                }
            }
        }
    }

    /// How loud the voice is, for the keyboard's dots, while the take listens.
    private func followVoice(_ take: Int) {
        voice?.cancel()
        voice = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.levelInterval)
                guard let self, self.status.take == take, self.status.phase == .recording else { return }
                self.channel?.publish(level: self.dictation.levels.last ?? 0)
            }
        }
    }

    /// The take has all its words: a dictation is done; what was said to the AI is written first.
    private func heardAll(_ take: Int) async {
        guard status.take == take, !status.final else { return }
        guard status.kind == .ask else { return takeEnded() }
        // As Whisper wrote them: the dictation's writing style (no capitals, no periods) is for
        // words typed as they are, and drops what tells one sentence from the next.
        let words = dictation.heard
        guard !words.isEmpty else { return takeEnded() }
        status.asked = words
        if let draft {
            await write(take, draft, change: words)
        } else {
            await write(take, .init(text: words), change: nil)
        }
    }

    /// Has the text in the field written again, or changed as one of the keyboard's keys says.
    private func rewrite(_ draft: DictationKeyboard.Draft, change: String?) async {
        guard standby != nil, !dictation.isRecording, status.phase != .writing else { return publish() }
        store.holdConnectionInBackground(Self.messageHold)
        status.take += 1
        status.kind = .rewrite
        status.text = ""
        status.asked = change
        status.final = false
        status.error = nil
        await write(status.take, draft, change: change)
    }

    private func write(_ take: Int, _ draft: DictationKeyboard.Draft, change: String?) async {
        status.phase = .writing
        extendStandby()
        let message = await store.composeMessage(draft, change: change)
        // Meanwhile the keyboard closed, or the microphone turned off.
        guard status.take == take, status.phase == .writing else { return }
        switch message {
        case .written(let text):
            status.text = text
            status.error = nil
        case .notWritten(let failure):
            Self.log.error("keyboard dictation: nothing was written: \(String(describing: failure), privacy: .public)")
            status.text = ""
            status.error = Self.explanation(failure)
        }
        takeEnded()
    }

    private static func explanation(_ failure: ComposedMessage.Failure) -> String {
        switch failure {
        case .offline: String(localized: "No connection, so nothing was written. Try again.")
        case .noMac: String(localized: "None of your Macs is online to write it.")
        case .outdated: String(localized: "Update Happier on your Mac to write with the AI.")
        case .failed: String(localized: "Your Mac couldn't write it. Try again.")
        }
    }

    private func takeEnded() {
        status.final = true
        status.phase = standby == nil ? .off : .ready
        extendStandby()
    }

    // MARK: The microphone

    /// Turns the microphone on for the keyboard. Only in front: iOS doesn't let an app in the background
    /// start recording (`KeyboardMicrophoneStart`).
    private func turnOnMicrophone() async {
        guard standby == nil else {
            start.settled()
            return extendStandby()
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            start.settled()
            status.error = String(localized: "Allow the microphone for Happier in Settings to dictate.")
            return publish()
        }
        do {
            standby = try await Microphone.shared.attach(.standby, onBuffer: { _ in }, onPhase: { [weak self] phase in
                // A call or another app took the microphone: it can't come back from the background.
                guard phase == .interrupted || phase == .waiting else { return }
                Task { @MainActor in self?.microphoneLost() }
            })
        } catch {
            Self.log.error("keyboard dictation: microphone didn't start: \(String(describing: error), privacy: .public)")
            let step = start.refused(inFront: Self.inFront)
            if step == .giveUp { status.error = error.localizedDescription }
            return follow(step)
        }
        start.settled()
        await WhisperRuntime.shared.keepLoadedInBackground(true)
        Self.log.notice("keyboard dictation: microphone on")
        startHeartbeat()
        status.phase = .ready
        extendStandby()
    }

    private func microphoneLost() {
        guard standby != nil else { return }
        Self.log.notice("keyboard dictation: the microphone was taken; turning off")
        turnOff()
    }

    private func extendStandby() {
        if standby != nil { status.standbyUntil = .now.addingTimeInterval(Self.standbyDuration) }
        publish()
    }

    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeatInterval)
                guard let self, !Task.isCancelled else { return }
                if let until = self.status.standbyUntil, until <= .now, !self.dictation.isRecording {
                    self.turnOff()
                    return
                }
                self.publish()
            }
        }
    }

    // MARK: The keyboard

    private func commandArrived() {
        guard let command = channel?.readCommand(), command.isFresh(), command.id != status.command else { return }
        status.command = command.id
        Self.log.notice("keyboard dictation: \(command.action.rawValue, privacy: .public)")
        switch command.action {
        case .start, .ask, .rewrite:
            if standby == nil {
                // Off (it ran out meanwhile): the keyboard opens the app instead.
                publish()
            } else if command.action == .rewrite {
                if let draft = command.draft { Task { await rewrite(draft, change: command.change) } }
            } else {
                Task { await startTake(command.action == .ask ? .ask : nil, about: command.draft) }
            }
        case .finish:
            Task { await finishTake() }
        case .cancel:
            if dictation.isRecording { dictation.stop() }
            if status.kind != nil { status.text = "" }
            takeEnded()
        case .microphone:
            microphoneAsked()
        case .endStandby:
            turnOff()
        case .next:
            Task { await nextTake() }
        }
    }

    private func publish() {
        status.heartbeat = .now
        channel?.publish(status)
    }
}
#endif

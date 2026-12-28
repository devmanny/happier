import AVFoundation
import HappierKit
import os
import SwiftUI
import WatchConnectivity
import WatchKit

/// The walkie-talkie on the wrist: what's said while the button is held goes, as one recording, to
/// the iPhone and from there to the computer that transcribes it for the conversation it names. The
/// watch keeps it (`WalkieOutbox`) until its message is in that conversation.
@MainActor
@Observable
final class WatchWalkie {
    enum State: Equatable {
        case idle
        case starting
        case talking(since: Date)
        /// Recorded; the iPhone doesn't have it yet.
        case sending
        case sent
        /// Cancelled a moment ago: it can still be sent.
        case cancelled(WalkieRecording)
        case failed(String)
    }

    static let shared = WatchWalkie()
    /// The last word is still coming when the button is let go.
    private static let tail = Duration.milliseconds(250)
    /// Less than this wasn't talking.
    private static let shortestSeconds = 0.4
    /// How long a cancelled one can be brought back.
    private static let undoSeconds = 6.0

    private(set) var state: State = .idle
    private(set) var button = WalkieButton()
    /// Said and not in its conversation yet, oldest first.
    private(set) var waiting: [WalkieOutbox.Item] = []
    /// The ones worth a look: cut short, or taking too long.
    private(set) var stuck: [WalkieOutbox.Item] = []

    @ObservationIgnored private let log = Logger(subsystem: "dev.happier.watch", category: "walkie")
    @ObservationIgnored private let outbox: WalkieOutbox?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var recorder: WalkieRecorder?
    @ObservationIgnored private var recovering: Task<Void, Never>?
    /// Cancelled and still there to bring back, with how long they are.
    @ObservationIgnored private var cancelledSeconds: [String: Double] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        do { outbox = try WalkieOutbox(folder: .applicationSupportDirectory.appending(path: "Walkie")) } catch {
            outbox = nil
            log.error("walkie-talkie has nowhere to record: \(String(describing: error), privacy: .public)")
        }
        refresh()
        let center = NotificationCenter.default
        observers = [
            // A call, Siri, a notification's sound: what's being said isn't over. The microphone comes back.
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.microphoneTaken() }
            },
            // The input changed under the engine (it stops itself): the same recording goes on with the new one.
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
                let changed = (note.object as? AVAudioEngine).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, let engine = self.engine, changed == ObjectIdentifier(engine) else { return }
                    self.microphoneTaken()
                }
            },
        ]
        recoverLeftovers()
    }

    var isTalking: Bool { if case .talking = state { true } else { false } }
    /// The microphone is on or coming up: nothing else may make a sound or move the screen.
    var isBusy: Bool { isTalking || state == .starting }

    // MARK: The button

    func press(for sessionId: String?) {
        perform(button.pressed(at: ProcessInfo.processInfo.systemUptime), for: sessionId)
    }

    func letGo() {
        perform(button.released(at: ProcessInfo.processInfo.systemUptime), for: nil)
    }

    /// The system took the touch away (a notification on top of the app): it goes on hands-free.
    func touchLost() {
        button.touchLost(at: ProcessInfo.processInfo.systemUptime)
    }

    /// The finger, still down, is this far above where it started: at the top, letting go cancels.
    func moved(up distance: Double) {
        let before = button.willCancel
        button.moved(up: distance / WKInterfaceDevice.current().screenBounds.height)
        if button.willCancel != before { WKInterfaceDevice.current().play(button.willCancel ? .failure : .click) }
    }

    /// The Action button and VoiceOver: start, or send.
    func toggle(for sessionId: String?) {
        perform(button.toggled(), for: sessionId)
    }

    /// Throws away what's being said, after a few seconds to change your mind.
    func cancel() {
        button.reset()
        guard let recorder = close(), let outbox else { return }
        let recording = recorder.recording
        WKInterfaceDevice.current().play(.stop)
        guard recorder.writer.seconds >= Self.shortestSeconds, (try? outbox.finish(recording, writer: recorder.writer)) != nil else {
            outbox.abandon(recording, writer: recorder.writer)
            state = .idle
            return
        }
        // Held, not deleted yet: if the app is closed now, it's there to decide.
        outbox.hold([recording])
        cancelledSeconds[recording.id] = recorder.writer.seconds
        state = .cancelled(recording)
        refresh()
        Task {
            try? await Task.sleep(for: .seconds(Self.undoSeconds))
            guard cancelledSeconds[recording.id] != nil else { return }
            cancelledSeconds[recording.id] = nil
            outbox.discard(recording)
            if state == .cancelled(recording) { state = .idle }
            refresh()
        }
    }

    /// It wasn't meant to be cancelled: it goes.
    func undoCancel() {
        guard case .cancelled(let recording) = state, let seconds = cancelledSeconds.removeValue(forKey: recording.id) else { return }
        outbox?.sendAgain(recording)
        WatchCards.shared.said(recording, seconds: seconds)
        state = .sending
        sendWaiting()
    }

    private func perform(_ action: WalkieButton.Action?, for sessionId: String?) {
        switch action {
        case .start: start(for: sessionId)
        case .send:
            guard let ending = recorder else { return }
            state = .sending
            Task {
                try? await Task.sleep(for: Self.tail)
                if recorder === ending { finish() }
            }
        case .cancel: cancel()
        case nil: break
        }
    }

    // MARK: Recording

    private func start(for sessionId: String?) {
        // Pressed again before the last one was closed.
        if recorder != nil { finish() }
        guard let sessionId, let outbox else { return fail(String(localized: "Choose who you talk to first.")) }
        switch AVAudioApplication.shared.recordPermission {
        case .granted: break
        case .undetermined:
            // The question covers the button: nothing is recorded this time.
            button.reset()
            state = .idle
            Task { _ = await AVAudioApplication.requestRecordPermission() }
            return
        default:
            return fail(String(localized: "Allow the microphone in Settings › Privacy & Security on this watch."))
        }
        guard let recording = WalkieRecording(sessionId: sessionId, startedAt: .now) else { return fail(String(localized: "Choose who you talk to first.")) }
        state = .starting
        WatchVoice.shared.stop("talking", keepingAudio: true)
        WatchEar.shared.lendMicrophone()
        do {
            let recorder = WalkieRecorder(recording, writer: try outbox.start(recording))
            self.recorder = recorder
            engine = try WatchMicrophone.start { recorder.receive($0) }
            state = .talking(since: .now)
            // The microphone is on: this tap says "go ahead".
            WKInterfaceDevice.current().play(.start)
        } catch {
            log.error("walkie-talkie couldn't record: \(String(describing: error), privacy: .public)")
            if let recorder = close() { outbox.abandon(recorder.recording, writer: recorder.writer) }
            fail(error.localizedDescription)
        }
    }

    private func finish() {
        guard let recorder = close(), let outbox else { return }
        guard recorder.writer.seconds >= Self.shortestSeconds else {
            outbox.abandon(recorder.recording, writer: recorder.writer)
            return fail(String(localized: "Too short. Hold the button while you talk."))
        }
        do { try outbox.finish(recorder.recording, writer: recorder.writer) } catch {
            log.error("walkie-talkie recording not kept: \(String(describing: error), privacy: .public)")
            return fail(String(localized: "Couldn't keep the recording."))
        }
        WatchCards.shared.said(recorder.recording, seconds: recorder.writer.seconds)
        WKInterfaceDevice.current().play(.stop)
        state = .sending
        sendWaiting()
    }

    /// Goes on with the same recording as soon as the microphone is free again. After half a minute (a
    /// call that was answered) what was said is sent as it is.
    private func microphoneTaken() {
        guard recorder != nil, recovering == nil else { return }
        recovering = Task {
            defer { recovering = nil }
            for attempt in 0..<30 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                guard !Task.isCancelled, let recorder else { return }
                if let engine { WatchMicrophone.stop(engine) }
                engine = nil
                do {
                    engine = try WatchMicrophone.start { recorder.receive($0) }
                    return
                } catch {
                    log.notice("walkie-talkie waits for the microphone: \(String(describing: error), privacy: .public)")
                }
            }
            button.reset()
            finish()
        }
    }

    /// Lets go of the microphone (Oído gets it back) and closes the recording.
    private func close() -> WalkieRecorder? {
        recovering?.cancel()
        recovering = nil
        if let engine { WatchMicrophone.stop(engine) }
        engine = nil
        let closed = recorder
        closed?.finish()
        recorder = nil
        if closed != nil || state == .starting {
            WatchMicrophone.release()
            WatchEar.shared.takeMicrophoneBack()
        }
        return closed
    }

    private func fail(_ message: String) {
        button.reset()
        state = .failed(message)
        WKInterfaceDevice.current().play(.failure)
    }

    // MARK: To the iPhone

    /// Every recording the iPhone should have and isn't already on its way. `transferFile` queues it until
    /// the phone is reachable, also across launches.
    func sendWaiting() {
        defer { refresh() }
        let session = WCSession.default
        guard let outbox, WCSession.isSupported(), session.activationState == .activated else { return }
        let going = Set(session.outstandingFileTransfers.compactMap { WalkieRecording(metadata: $0.file.metadata)?.fileName })
        for recording in outbox.toSend() where !going.contains(recording.fileName) {
            session.transferFile(outbox.url(recording), metadata: recording.metadata)
        }
    }

    /// The phone has it, or it couldn't go (it stays, and goes again by itself).
    func finished(_ recording: WalkieRecording, failure: String?) {
        if let failure {
            log.error("walkie-talkie recording not handed over: \(failure, privacy: .public)")
            if state == .sending { state = .failed(String(localized: "Saved here. It goes when your iPhone is near.")) }
            refresh()
            return
        }
        outbox?.handedOver(recording)
        refresh()
        guard state == .sending else { return }
        state = .sent
        WKInterfaceDevice.current().play(.success)
        Task {
            try? await Task.sleep(for: .seconds(3))
            if state == .sent { state = .idle }
        }
    }

    func unconfirmed(in sessionId: String) -> [String] { outbox?.unconfirmed(in: sessionId) ?? [] }

    /// Their messages are in the conversation: the watch can let go of them.
    func arrived(_ ids: [String]) {
        guard !ids.isEmpty else { return refresh() }
        outbox?.arrived(ids)
        refresh()
    }

    func sendAgain(_ item: WalkieOutbox.Item) {
        outbox?.sendAgain(item.recording)
        sendWaiting()
    }

    func discard(_ item: WalkieOutbox.Item) {
        for transfer in WCSession.default.outstandingFileTransfers where WalkieRecording(metadata: transfer.file.metadata) == item.recording { transfer.cancel() }
        outbox?.discard(item.recording)
        refresh()
    }

    private func refresh() {
        waiting = (outbox?.items ?? []).filter { cancelledSeconds[$0.id] == nil }
        stuck = waiting.filter { $0.isHeld || outbox?.isLate($0.recording) == true }
    }

    /// The app was closed while you talked: what you'd said is rebuilt, and waits for you to send it.
    private func recoverLeftovers() {
        guard let outbox, !outbox.leftovers.isEmpty else { return }
        let leftovers = outbox.leftovers, folder = outbox.folder
        Task {
            let recovered = await Task.detached(priority: .utility) { leftovers.filter { WalkieOutbox.rebuild($0, in: folder) } }.value
            outbox.hold(recovered)
            refresh()
        }
    }
}

/// Writes one recording as it's said, on its own queue, whatever it lasts.
final class WalkieRecorder: @unchecked Sendable {
    private static let log = Logger(subsystem: "dev.happier.watch", category: "walkie")
    let recording: WalkieRecording
    /// Touched only on the queue, or after `finish()`.
    let writer: WalkieWriter
    private let queue = DispatchQueue(label: "dev.happier.watch.walkie", qos: .userInitiated)
    private let resampler = OidoResampler()
    private var finished = false

    init(_ recording: WalkieRecording, writer: WalkieWriter) {
        self.recording = recording
        self.writer = writer
    }

    /// From the tap's thread: copied (the engine reuses its buffer), then written on the queue.
    func receive(_ buffer: AVAudioPCMBuffer) {
        guard let copy = buffer.copy() as? AVAudioPCMBuffer else { return }
        queue.async {
            guard !self.finished, let samples = self.resampler.samples(from: copy), !samples.isEmpty else { return }
            do { try self.writer.append(samples) } catch {
                Self.log.error("walkie-talkie write failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Nothing is written after this.
    func finish() { queue.sync { finished = true } }
}

import AVFoundation
import HappierKit
import os
import SwiftUI
import WatchConnectivity
import WatchKit

/// The walkie-talkie on the wrist: what's said while the button is held goes, as one recording, to
/// the iPhone and from there to the computer that transcribes it for the conversation it names. A
/// recording waits on the watch until the phone has it.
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
        case failed(String)
    }

    static let shared = WatchWalkie()
    /// The last word is still coming when the button is let go.
    private static let tail = Duration.milliseconds(250)
    /// Less than this wasn't talking.
    private static let shortestSeconds = 0.4

    private(set) var state: State = .idle
    private(set) var button = WalkieButton()

    @ObservationIgnored private let log = Logger(subsystem: "dev.happier.watch", category: "walkie")
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var recorder: WalkieRecorder?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        WalkieRecorder.dropUnfinished()
        let center = NotificationCenter.default
        observers = [
            // A call or Siri ends what's being said: it's sent, not lost.
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.endedBySystem() }
            },
            // The input changed under the engine (it stops itself): the same recording goes on with the new one.
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
                let changed = (note.object as? AVAudioEngine).map(ObjectIdentifier.init)
                MainActor.assumeIsolated { self?.inputChanged(changed) }
            },
        ]
    }

    var isTalking: Bool { if case .talking = state { true } else { false } }

    // MARK: The button

    func press(for sessionId: String?) {
        perform(button.pressed(at: ProcessInfo.processInfo.systemUptime), for: sessionId)
    }

    func letGo() {
        perform(button.released(at: ProcessInfo.processInfo.systemUptime), for: nil)
    }

    /// The Action button and VoiceOver: start, or send.
    func toggle(for sessionId: String?) {
        perform(button.toggled(), for: sessionId)
    }

    /// Throws away what's being said.
    func cancel() {
        button.reset()
        guard engine != nil else { return }
        close()?.discard()
        state = .idle
        WKInterfaceDevice.current().play(.failure)
    }

    private func perform(_ action: WalkieButton.Action?, for sessionId: String?) {
        switch action {
        case .start: start(for: sessionId)
        case .send:
            guard engine != nil else { return }
            state = .sending
            let ending = recorder
            Task {
                try? await Task.sleep(for: Self.tail)
                if recorder === ending { finish() }
            }
        case nil: break
        }
    }

    // MARK: Recording

    private func start(for sessionId: String?) {
        // Pressed again before the last one was closed.
        if engine != nil { finish() }
        guard let sessionId else { return fail(String(localized: "Choose who you talk to first.")) }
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
        state = .starting
        WatchVoice.shared.stop(keepingAudio: true)
        WatchEar.shared.lendMicrophone()
        do {
            let recorder = try WalkieRecorder(sessionId: sessionId)
            engine = try WatchMicrophone.start { recorder.receive($0) }
            self.recorder = recorder
            state = .talking(since: .now)
            // The microphone is on: this tap says "go ahead".
            WKInterfaceDevice.current().play(.start)
        } catch {
            log.error("walkie-talkie couldn't record: \(String(describing: error), privacy: .public)")
            _ = close()
            fail(error.localizedDescription)
        }
    }

    private func finish() {
        guard engine != nil else { return }
        guard let recorder = close() else { return }
        guard recorder.seconds >= Self.shortestSeconds else {
            recorder.discard()
            return fail(String(localized: "Too short. Hold the button while you talk."))
        }
        guard recorder.keep() else { return fail(String(localized: "Couldn't keep the recording.")) }
        WatchCards.shared.said(to: recorder.sessionId)
        WKInterfaceDevice.current().play(.stop)
        state = .sending
        sendWaiting()
    }

    private func endedBySystem() {
        guard recorder != nil else { return }
        button.reset()
        finish()
    }

    private func inputChanged(_ changed: ObjectIdentifier?) {
        guard let recorder, let engine, changed == ObjectIdentifier(engine) else { return }
        WatchMicrophone.stop(engine)
        do {
            self.engine = try WatchMicrophone.start { recorder.receive($0) }
        } catch {
            log.error("walkie-talkie lost the microphone: \(String(describing: error), privacy: .public)")
            endedBySystem()
        }
    }

    /// Lets go of the microphone (Oído gets it back) and closes the recording.
    private func close() -> WalkieRecorder? {
        if let engine { WatchMicrophone.stop(engine) }
        engine = nil
        let closed = recorder
        closed?.finish()
        recorder = nil
        WatchMicrophone.release()
        WatchEar.shared.takeMicrophoneBack()
        return closed
    }

    private func fail(_ message: String) {
        button.reset()
        state = .failed(message)
        WKInterfaceDevice.current().play(.failure)
    }

    // MARK: To the iPhone

    /// Every recording that isn't already on its way. `transferFile` queues it until the phone is
    /// reachable, also across launches.
    func sendWaiting() {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated else { return }
        let going = Set(session.outstandingFileTransfers.compactMap { WalkieRecording(metadata: $0.file.metadata)?.fileName })
        for recording in WalkieRecorder.kept() where !going.contains(recording.fileName) {
            session.transferFile(WalkieRecorder.folder.appending(path: recording.fileName), metadata: recording.metadata)
        }
    }

    /// The phone has it, or it couldn't go (it stays, and goes the next time the app is in front).
    func finished(_ recording: WalkieRecording, failure: String?) {
        if let failure {
            log.error("walkie-talkie recording not sent: \(failure, privacy: .public)")
            if state == .sending { state = .failed(String(localized: "Your iPhone didn't get it. It goes again when you open Happier here.")) }
            return
        }
        try? FileManager.default.removeItem(at: WalkieRecorder.folder.appending(path: recording.fileName))
        guard state == .sending, WalkieRecorder.kept().isEmpty else { return }
        state = .sent
        WKInterfaceDevice.current().play(.success)
        Task {
            try? await Task.sleep(for: .seconds(3))
            if state == .sent { state = .idle }
        }
    }
}

/// Writes one recording as it's said, on its own queue, whatever it lasts.
final class WalkieRecorder: @unchecked Sendable {
    static var folder: URL { URL.applicationSupportDirectory.appending(path: "Walkie") }

    private static let log = Logger(subsystem: "dev.happier.watch", category: "walkie")
    /// Everything below is touched only on this queue, or after `finish()`.
    private let queue = DispatchQueue(label: "dev.happier.watch.walkie", qos: .userInitiated)
    private let resampler = OidoResampler()
    private let writer: OidoM4AWriter
    private let recording: WalkieRecording
    private let partial: URL
    private var finished = false

    init(sessionId: String) throws {
        guard let recording = WalkieRecording(sessionId: sessionId, startedAt: .now) else { throw CocoaError(.fileWriteInvalidFileName) }
        self.recording = recording
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        // Not a recording's name until it's closed; `.m4a` so the file is AAC.
        partial = Self.folder.appending(path: "\(recording.id).partial.m4a")
        writer = try OidoM4AWriter(url: partial)
    }

    var sessionId: String { recording.sessionId }
    var seconds: Double { Double(writer.sampleCount) / Double(Oido.sampleRate) }

    /// Kept for the phone, oldest first.
    static func kept() -> [WalkieRecording] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().compactMap { WalkieRecording(fileName: $0) }
    }

    /// At launch: a recording cut short by the app closing can't be read.
    static func dropUnfinished() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasSuffix(".partial.m4a") { try? FileManager.default.removeItem(at: folder.appending(path: name)) }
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

    func finish() {
        queue.sync {
            guard !finished else { return }
            finished = true
            writer.close()
        }
    }

    func keep() -> Bool {
        do {
            try FileManager.default.moveItem(at: partial, to: Self.folder.appending(path: recording.fileName))
            return true
        } catch {
            Self.log.error("walkie-talkie recording not kept: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    func discard() { try? FileManager.default.removeItem(at: partial) }
}

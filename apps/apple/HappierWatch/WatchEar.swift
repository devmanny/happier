import AVFoundation
import HappierKit
import os
import SwiftUI
import WatchConnectivity
import WatchKit

/// Oído on the wrist: records while you ask it to, also with the screen off, and hands the iPhone
/// what it heard in finished pieces of a minute (`OidoWatchRecording`). The phone chunks them with
/// its own speech gate and sends them to the Mac with its own Oído's, as the device "reloj". No
/// classifier and no relay here; a piece waits on the watch until the phone has it.
///
/// watchOS lets a recording start only with the app in front; once started it goes on in the
/// background (`UIBackgroundModes: audio`). A call or Siri stops it: it shows as paused, with a tap
/// on the wrist, and comes back when the app is in front again.
@MainActor
@Observable
final class WatchEar {
    enum State: Equatable {
        case off
        case starting
        case listening
        case interrupted
        case failed(String)
    }

    static let shared = WatchEar()

    private(set) var state: State = .off
    private(set) var since: Date?
    /// Finished pieces the iPhone doesn't have yet.
    private(set) var waiting = 0

    @ObservationIgnored private let log = Logger(subsystem: "dev.happier.watch", category: "oido")
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var recorder: PieceRecorder?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    private static let wantsKey = "oido.listening"

    var isOn: Bool { state == .starting || state == .listening || state == .interrupted }

    private init() {
        PieceRecorder.dropUnfinished()
        refreshWaiting()
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let began = raw.flatMap(AVAudioSession.InterruptionType.init) == .began
                MainActor.assumeIsolated { self?.interruption(began: began) }
            },
            // The input changed under the engine (it stops itself): the same as an interruption that ended.
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.state == .listening else { return }
                    self.interruption(began: true)
                    self.interruption(began: false)
                }
            },
        ]
    }

    var isListening: Bool { state == .listening || state == .starting }

    /// The row's tap and the Oído shortcut (the Ultra's Action button): stop, or listen (again).
    func toggle() {
        if isListening { stop() } else { Task { await start() } }
    }

    /// Listens, also after a call paused it. Only with the app in front (a tap, or the shortcut, which opens it).
    func start() async {
        guard !isListening else { return }
        // It would hear the watch reading.
        WatchVoice.shared.stop("oído")
        UserDefaults.standard.set(true, forKey: Self.wantsKey)
        state = .starting
        guard await AVAudioApplication.requestRecordPermission() else {
            state = .failed(String(localized: "Allow the microphone in Settings › Privacy & Security on this watch."))
            return
        }
        guard state == .starting else { return }
        listen()
    }

    /// Stops; the last piece goes to the iPhone marked as the end of the recording.
    func stop() {
        UserDefaults.standard.set(false, forKey: Self.wantsKey)
        close(final: true)
        state = .off
    }

    /// In front again: what's waiting goes to the phone, and a recording that a call paused (or the
    /// system closed with the app) starts again.
    func appBecameActive() {
        sendWaiting()
        switch state {
        case .interrupted: listenAgain()
        case .off where UserDefaults.standard.bool(forKey: Self.wantsKey): Task { await start() }
        default: break
        }
    }

    // MARK: Recording

    private func listen() {
        do {
            let recorder = try PieceRecorder { Task { @MainActor in WatchEar.shared.sendWaiting() } }
            engine = try WatchMicrophone.start { recorder.receive($0) }
            self.recorder = recorder
            since = Date()
            state = .listening
        } catch {
            log.error("oido couldn't listen: \(String(describing: error), privacy: .public)")
            close(final: false)
            state = .failed(error.localizedDescription)
        }
    }

    // MARK: The walkie-talkie's turn

    /// The walkie-talkie has the microphone: an order to an agent isn't something Oído overheard.
    @ObservationIgnored private var lent = false

    func lendMicrophone() {
        guard state == .listening else { return }
        lent = true
        close(final: false)
        state = .interrupted
    }

    func takeMicrophoneBack() {
        guard lent else { return }
        lent = false
        if state == .interrupted { listenAgain() }
    }

    private func listenAgain() {
        guard !lent else { return }
        // watchOS refuses to start a recording from the background.
        guard WKApplication.shared().applicationState == .active else { return }
        state = .starting
        listen()
    }

    private func interruption(began: Bool) {
        if began {
            guard state == .listening else { return }
            close(final: false)
            state = .interrupted
            WKInterfaceDevice.current().play(.failure)
        } else if state == .interrupted {
            listenAgain()
        }
    }

    private func close(final: Bool) {
        if let engine { WatchMicrophone.stop(engine) }
        engine = nil
        recorder?.finish(final: final)
        recorder = nil
        WatchMicrophone.release()
        since = nil
        sendWaiting()
    }

    // MARK: To the iPhone

    /// Every finished piece that isn't already on its way. `transferFile` queues it until the phone
    /// is reachable, also across launches.
    func sendWaiting() {
        let session = WCSession.default
        if WCSession.isSupported(), session.activationState == .activated {
            let going = Set(session.outstandingFileTransfers.compactMap { OidoWatchRecording(metadata: $0.file.metadata)?.fileName })
            for url in PieceRecorder.finishedPieces() where !going.contains(url.lastPathComponent) {
                guard let piece = OidoWatchRecording(fileName: url.lastPathComponent) else { continue }
                session.transferFile(url, metadata: piece.metadata)
            }
        }
        refreshWaiting()
    }

    /// The phone has the piece: it leaves the watch.
    func delivered(_ piece: OidoWatchRecording) {
        try? FileManager.default.removeItem(at: PieceRecorder.folder.appending(path: piece.fileName))
        refreshWaiting()
    }

    private func refreshWaiting() {
        waiting = PieceRecorder.finishedPieces().count
    }
}

/// The watch's microphone, for Oído or the walkie-talkie: one at a time.
@MainActor
enum WatchMicrophone {
    /// `receive` is called on the engine's audio thread, with a buffer the engine reuses.
    static func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> AVAudioEngine {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // A format without a microphone behind it would raise an exception Swift can't catch.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw WatchEarError.noMicrophone }
        input.installTap(onBus: 0, bufferSize: 4096, format: format, block: tap(receive))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        return engine
    }

    static func stop(_ engine: AVAudioEngine) {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    static func release() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Made outside the main actor: the engine calls it on its audio thread.
    nonisolated private static func tap(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in receive(buffer) }
    }
}

enum WatchEarError: LocalizedError {
    case noMicrophone

    var errorDescription: String? { String(localized: "The watch's microphone isn't available right now.") }
}

/// Writes the microphone's audio in pieces on its own queue: AAC as it comes (`OidoM4AWriter`),
/// each piece renamed, once closed, after when it began (`OidoWatchRecording`).
final class PieceRecorder: @unchecked Sendable {
    /// One minute: what's said on the wrist reaches the Mac within about a minute (Manny's ask, Dec
    /// 2026), and a recording the system cuts short (an unfinished AAC file can't be read) loses at
    /// most that. Shorter pieces mean more transfers to the phone, so more of the watch's battery.
    static let pieceSamples = 60 * Oido.sampleRate
    static var folder: URL { URL.applicationSupportDirectory.appending(path: "Oido/pieces") }

    private static let log = Logger(subsystem: "dev.happier.watch", category: "oido")
    /// Everything below is touched only on this queue.
    private let queue = DispatchQueue(label: "dev.happier.watch.oido", qos: .userInitiated)
    private let onPiece: @Sendable () -> Void
    private let resampler = OidoResampler()
    private var writer: OidoM4AWriter?
    private var piece: OidoWatchRecording?
    private var finished = false

    init(onPiece: @escaping @Sendable () -> Void) throws {
        self.onPiece = onPiece
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
    }

    /// Pieces closed and named, oldest first.
    static func finishedPieces() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { OidoWatchRecording(fileName: $0) != nil }.sorted().map { folder.appending(path: $0) }
    }

    /// At launch: a piece being written when the app was closed was never finished, and can't be read.
    static func dropUnfinished() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasSuffix(".partial.m4a") { try? FileManager.default.removeItem(at: folder.appending(path: name)) }
    }

    /// From the tap's thread: copied (the engine reuses its buffer), then written on the queue.
    func receive(_ buffer: AVAudioPCMBuffer) {
        guard let copy = buffer.copy() as? AVAudioPCMBuffer else { return }
        let arrived = Date()
        queue.async { self.write(copy, arrived: arrived) }
    }

    /// The last of the audio goes into the current piece, which is closed (`final`: it ends the recording).
    func finish(final: Bool) {
        queue.sync {
            close(final: final)
            finished = true
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer, arrived: Date) {
        guard !finished, let samples = resampler.samples(from: buffer), !samples.isEmpty else { return }
        let duration = Double(samples.count) / Double(Oido.sampleRate)
        // A piece's clock is its sample count. Audio that stopped coming for a while would put the rest
        // of the piece at the wrong time: a new piece starts at the real time instead.
        if let writer, let piece {
            let expected = piece.startedAt.addingTimeInterval(Double(writer.sampleCount) / Double(Oido.sampleRate) + duration)
            if abs(arrived.timeIntervalSince(expected)) > 2 { close(final: false) }
        }
        if writer == nil { open(at: arrived.addingTimeInterval(-duration)) }
        guard let writer, let piece else { return }
        do {
            try writer.append(samples)
        } catch {
            Self.log.error("oido piece write failed: \(String(describing: error), privacy: .public)")
            close(final: false)
            return
        }
        if writer.sampleCount >= Self.pieceSamples {
            let next = piece.startedAt.addingTimeInterval(Double(writer.sampleCount) / Double(Oido.sampleRate))
            close(final: false)
            open(at: next)
        }
    }

    private func open(at date: Date) {
        let piece = OidoWatchRecording(startedAt: date, final: false)
        do {
            writer = try OidoM4AWriter(url: partialURL(piece))
            self.piece = piece
        } catch {
            Self.log.error("oido piece not created: \(String(describing: error), privacy: .public)")
            writer = nil
            self.piece = nil
        }
    }

    private func close(final: Bool) {
        guard let writer, let piece else { return }
        writer.close()
        self.writer = nil
        self.piece = nil
        let partial = partialURL(piece)
        guard writer.sampleCount > 0 else {
            try? FileManager.default.removeItem(at: partial)
            return
        }
        let named = OidoWatchRecording(startedAt: piece.startedAt, final: final, id: piece.id)
        do {
            try FileManager.default.moveItem(at: partial, to: Self.folder.appending(path: named.fileName))
            onPiece()
        } catch {
            Self.log.error("oido piece not kept: \(String(describing: error), privacy: .public)")
        }
    }

    /// Not a piece's name (`OidoWatchRecording` refuses it) until it's closed; `.m4a` so the file is AAC.
    private func partialURL(_ piece: OidoWatchRecording) -> URL {
        Self.folder.appending(path: "\(piece.id).partial.m4a")
    }
}

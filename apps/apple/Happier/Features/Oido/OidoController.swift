import AVFoundation
import HappierKit
import os
import SwiftUI
#if os(macOS)
import ServiceManagement
#else
import UIKit
#endif

/// Oído: listens all day, keeps only the speech, and sends it in chunks to the Mac that
/// transcribes it (the `oido` server's inbox). The audio travels through the relay like any file
/// the app sends to a machine (end-to-end encrypted, daemon bulk transfer), so it works away from
/// the office network too. App-wide, not per session: Settings › Oído and, on the Mac, the menu bar.
@MainActor
@Observable
final class OidoController {
    enum State: Equatable {
        case paused
        case starting
        case listening
        /// On, but a call or another app has the microphone (or it isn't free yet): it comes back by itself.
        case interrupted
        case failed(String)
    }

    nonisolated private static let log = Logger(subsystem: "dev.happier.apple", category: "oido")
    private enum Key {
        static let listening = "oido.listening"
        static let machineId = "oido.machineId"
        static let remoteDirectory = "oido.remoteDirectory"
        static let deviceId = "oido.deviceId"
        static let showInMenuBar = "oido.showInMenuBar"
        static let conversation = "oido.conversation"
        static let conversationTiming = "oido.conversationTiming"
        static let callAudio = "oido.callAudio"
    }

    /// Where the daemon writes the chunks: relative to the Mac mini's home folder. `oido serve`
    /// reads `<data_dir>/inbox` with `[inbox] enabled = true`.
    static let defaultRemoteDirectory = ".local/share/oido/inbox"

    private(set) var state: State = .paused {
        didSet { holdConnectionWhileListening() }
    }
    private(set) var upload = OidoUploader.Status()
    private(set) var levelDBFS: Float = -120
    private(set) var hearingSpeech = false
    private(set) var listeningSince: Date?

    var machineId: String? {
        didSet {
            UserDefaults.standard.set(machineId, forKey: Key.machineId)
            reconfigureUploads()
        }
    }

    var remoteDirectory: String {
        didSet {
            UserDefaults.standard.set(remoteDirectory, forKey: Key.remoteDirectory)
            reconfigureUploads()
        }
    }

    /// The name the transcripts carry (`device_id`); the Python client's default for this Mac, so a
    /// switch from it keeps one timeline. Takes effect on the next start.
    var deviceId: String {
        didSet { UserDefaults.standard.set(deviceId, forKey: Key.deviceId) }
    }

    var showInMenuBar: Bool {
        didSet {
            // The menu bar item sets it again whenever the app updates its scenes. Any write to the
            // defaults, even of the same value, redraws every view that stores a setting there
            // (the window with the session list), and that update set it again: a core kept busy
            // for as long as a window showed.
            guard showInMenuBar != oldValue else { return }
            UserDefaults.standard.set(showInMenuBar, forKey: Key.showInMenuBar)
        }
    }

    /// Conversation mode: what's said goes at each pause instead of every few minutes, so a call's
    /// or a meeting's transcript shows up while it happens. Listening starts over to apply it.
    var conversationMode: Bool {
        didSet {
            guard conversationMode != oldValue else { return }
            UserDefaults.standard.set(conversationMode, forKey: Key.conversation)
            listenAgain()
        }
    }

    #if os(macOS)
    /// In conversation mode on the Mac, also what it plays (a call's other side), labeled "Ellos";
    /// the microphone's speech is then "Tú". Headphones keep the other side out of the microphone.
    var callAudio: Bool {
        didSet {
            guard callAudio != oldValue else { return }
            UserDefaults.standard.set(callAudio, forKey: Key.callAudio)
            if conversationMode { listenAgain() }
        }
    }
    /// Why the call's audio isn't coming (the microphone goes on regardless).
    private(set) var callAudioError: String?
    private var callCapture: OidoCapture?

    /// Whether this listening labels and adds the call's side.
    private var hearsCall: Bool { conversationMode && callAudio }
    #endif

    /// When conversation chunks go (adjustable in Settings › Oído).
    var conversationTiming: OidoConversationTiming {
        didSet {
            guard conversationTiming != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(conversationTiming), forKey: Key.conversationTiming)
            if conversationMode { listenAgain() }
        }
    }

    private let store: HappierStore
    /// What every device's Oído heard lately, and the sessions that listen to one.
    @ObservationIgnored private(set) var live: OidoLive!
    private let spool: OidoSpool?
    private let uploader: OidoUploader?
    private var capture: OidoCapture?
    /// Wakes the uploader whenever the relay connection comes back (the app returning to the front).
    @ObservationIgnored private var connectionWatch: Task<Void, Never>?
    #if os(macOS)
    /// Keeps the Mac awake and out of App Nap while listening (as `caffeinate -i` did for the Python client).
    private var activity: NSObjectProtocol?
    #endif

    init(store: HappierStore) {
        self.store = store
        let defaults = UserDefaults.standard
        let directory = defaults.string(forKey: Key.remoteDirectory) ?? Self.defaultRemoteDirectory
        machineId = defaults.string(forKey: Key.machineId)
        remoteDirectory = directory
        deviceId = defaults.string(forKey: Key.deviceId) ?? Self.defaultDeviceId()
        showInMenuBar = defaults.object(forKey: Key.showInMenuBar) as? Bool ?? true
        conversationMode = defaults.bool(forKey: Key.conversation)
        #if os(macOS)
        callAudio = defaults.bool(forKey: Key.callAudio)
        #endif
        conversationTiming = defaults.data(forKey: Key.conversationTiming)
            .flatMap { try? JSONDecoder().decode(OidoConversationTiming.self, from: $0) } ?? OidoConversationTiming()
        let sink = StatusSink()
        var failure: Error?
        do {
            let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appending(path: "Oido/spool")
            let spool = try OidoSpool(directory: folder)
            self.spool = spool
            uploader = OidoUploader(spool: spool, remoteDirectory: directory, transport: nil, onStatus: { status in
                Task { @MainActor in sink.controller?.upload = status }
            })
        } catch {
            spool = nil
            uploader = nil
            failure = error
        }
        sink.controller = self
        live = OidoLive(store: store)
        live.controller = self
        if let failure {
            Self.log.error("oido spool unavailable: \(String(describing: failure), privacy: .public)")
            state = .failed(failure.localizedDescription)
        }
    }

    /// Hands the uploader's reports to the controller once it exists.
    private final class StatusSink: @unchecked Sendable {
        @MainActor weak var controller: OidoController?
    }

    /// At launch: send what an earlier run left queued, and listen again if it was listening.
    func resume() {
        guard let uploader else { return }
        store.restore()
        reconfigureUploads()
        Task { await uploader.start() }
        watchConnection(uploader)
        if wantsToListen { Task { await start() } }
        #if os(iOS)
        takeWatchRecordings()
        #endif
    }

    /// Whether the user turned Oído on (kept across launches; a call or a failure doesn't change it).
    private var wantsToListen: Bool { UserDefaults.standard.bool(forKey: Key.listening) }

    /// On: listening, coming up, or waiting for the microphone to be free again.
    var isListening: Bool { state == .listening || state == .starting || state == .interrupted }

    /// Chunks that failed to send while the app was in the background (the relay connection
    /// closes there) go as soon as the connection is back, instead of at the next backoff.
    private func watchConnection(_ uploader: OidoUploader) {
        connectionWatch?.cancel()
        connectionWatch = Task { [store] in
            for await online in Observations({ @MainActor in store.connection == .online }) where online {
                await uploader.wake()
            }
        }
    }

    /// The phone in a pocket sends what it hears as it goes, not when the app is next opened:
    /// listening keeps the app running in the background (audio), and this keeps the relay
    /// connection, which otherwise closes with the app, open with it.
    private static let listeningHold = "oido-listening"

    private func holdConnectionWhileListening() {
        if isListening {
            store.holdConnectionInBackground(Self.listeningHold)
        } else {
            store.releaseConnectionInBackground(Self.listeningHold)
        }
    }

    /// Back in front: an Oído that's on but failed (the microphone permission given meanwhile, an
    /// earlier launch in the background) tries again. The microphone itself recovers on its own.
    func appBecameActive() {
        if wantsToListen, case .failed = state { Task { await start() } }
    }

    func toggle() {
        if isListening { pause() } else { Task { await start() } }
    }

    func start() async {
        guard !isListening, let spool else { return }
        UserDefaults.standard.set(true, forKey: Key.listening)
        state = .starting
        guard await AVAudioApplication.requestRecordPermission() else {
            state = .failed(OidoCaptureError.permissionDenied.localizedDescription)
            return
        }
        guard state == .starting else { return }
        #if os(macOS)
        let source = "happier-macos"
        #else
        let source = "happier-ios"
        #endif
        var settings = OidoPipeline.Settings(deviceId: deviceId, source: source)
        if conversationMode { settings.conversation = conversationTiming }
        #if os(macOS)
        if hearsCall { settings.speaker = "Tú" }
        #endif
        let pipeline = OidoPipeline(settings: settings, spool: spool, makeClassifier: Self.makeClassifier)
        let uploader = uploader
        let sink = CaptureSink()
        sink.controller = self
        let capture = OidoCapture(pipeline: pipeline, onChunks: { _ in
            Task { await uploader?.wake() }
        }, onSnapshot: { snapshot in
            Task { @MainActor in
                guard let controller = sink.current else { return }
                controller.levelDBFS = snapshot.levelDBFS
                controller.hearingSpeech = snapshot.hearingSpeech
            }
        }, onPhase: { phase in
            Task { @MainActor in sink.current?.microphoneChanged(phase) }
        }, onFailure: { message in
            Task { @MainActor in sink.current?.captureFailed(message) }
        })
        sink.capture = capture
        // Set first: pausing while the microphone comes up stops this capture.
        self.capture = capture
        do {
            try await capture.start()
        } catch {
            guard self.capture === capture else { return }
            self.capture = nil
            state = .failed(error.localizedDescription)
            return
        }
        guard self.capture === capture else { return }
        #if os(macOS)
        if hearsCall { await startCallCapture(spool: spool) }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: "Oído is listening")
        #endif
    }

    nonisolated private static func makeClassifier() -> any OidoSpeechClassifier {
        do { return try OidoSoundClassifier() } catch {
            log.error("sound classifier unavailable, using loudness: \(String(describing: error), privacy: .public)")
            return OidoLoudnessClassifier()
        }
    }

    #if os(macOS)
    /// The call's side beside the microphone: its own speech gate and chunks, labeled "Ellos".
    private func startCallCapture(spool: OidoSpool) async {
        var settings = OidoPipeline.Settings(deviceId: deviceId, source: "happier-macos-call")
        settings.conversation = conversationTiming
        settings.speaker = "Ellos"
        let pipeline = OidoPipeline(settings: settings, spool: spool, makeClassifier: Self.makeClassifier)
        let uploader = uploader
        let sink = CallSink()
        sink.controller = self
        let capture = OidoCapture(pipeline: pipeline, input: .systemAudio, onChunks: { _ in
            Task { await uploader?.wake() }
        }, onSnapshot: { _ in }, onPhase: { _ in }, onFailure: { message in
            Task { @MainActor in sink.controller?.callAudioError = message }
        })
        do {
            try await capture.start()
            guard isListening else { return capture.stop() }
            callCapture = capture
            callAudioError = nil
        } catch {
            Self.log.error("oido call audio: \(String(describing: error), privacy: .public)")
            callAudioError = error.localizedDescription
        }
    }

    private final class CallSink: @unchecked Sendable {
        @MainActor weak var controller: OidoController?
    }
    #endif

    /// Hands a capture's reports to the controller while it's still the current capture (a late
    /// report from one already paused changes nothing), without a cycle.
    private final class CaptureSink: @unchecked Sendable {
        @MainActor weak var controller: OidoController?
        @MainActor weak var capture: OidoCapture?

        @MainActor var current: OidoController? {
            guard let controller, let capture, controller.capture === capture else { return nil }
            return controller
        }
    }

    private func microphoneChanged(_ phase: MicrophoneRecovery.Phase) {
        switch phase {
        case .running:
            if listeningSince == nil { listeningSince = Date() }
            state = .listening
        case .starting:
            if state != .listening { state = .starting }
        case .interrupted, .waiting:
            levelDBFS = -120
            hearingSpeech = false
            state = .interrupted
        case .off:
            break
        }
    }

    /// A new pipeline for changed settings: what was heard is queued, and listening goes on.
    private func listenAgain() {
        guard isListening else { return }
        stopCapture()
        state = .paused
        Task { await start() }
    }

    func pause() {
        UserDefaults.standard.set(false, forKey: Key.listening)
        stopCapture()
        state = .paused
    }

    private func stopCapture() {
        capture?.stop()
        capture = nil
        #if os(macOS)
        callCapture?.stop()
        callCapture = nil
        #endif
        listeningSince = nil
        levelDBFS = -120
        hearingSpeech = false
        #if os(macOS)
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        #endif
        Task { await uploader?.wake() }
    }

    private func captureFailed(_ message: String) {
        Self.log.error("oido capture failed: \(message, privacy: .public)")
        stopCapture()
        state = .failed(message)
    }

    /// Try sending now (the button beside a failed upload).
    func retryUploads() {
        Task { await uploader?.wake() }
    }

    private func reconfigureUploads() {
        guard let uploader else { return }
        let transport: OidoRelayTransport? = machineId.map { machineId in
            OidoRelayTransport { [store] method, params in
                try await store.machineRPC(machineId, method: method, params: params)
            }
        }
        let directory = remoteDirectory
        Task { await uploader.configure(transport: transport, remoteDirectory: directory) }
    }

    /// `oido.config.default_device_id`: the host name's first label, lowercased.
    static func defaultDeviceId() -> String {
        #if os(macOS)
        let raw = ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init) ?? "mac"
        #else
        let raw = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #endif
        return Oido.deviceId(from: raw) ?? "mac"
    }

    // MARK: Apple Watch

    #if os(iOS)
    /// What Oído on the Apple Watch recorded, as it arrived (`WatchBridge`), until it's chunked into
    /// the spool; a piece that can't be read goes to `rejected/`, as the server's inbox does.
    nonisolated static var watchFolder: URL { URL.applicationSupportDirectory.appending(path: "Oido/watch") }
    @ObservationIgnored private var takingWatchRecordings = false
    /// The phone in a pocket: what the watch sent goes to the Mac now, not when the app is next
    /// opened. The relay connection (which otherwise closes with the app in the background) and the
    /// background time iOS grants are held until the spool is empty, or until iOS ends that time.
    private static let watchHold = "oido-watch"
    @ObservationIgnored private var watchBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var sendingWatchRecordings: Task<Void, Never>?

    /// Keeps a piece the watch sent before its `WCSessionFile` goes away (when the delegate returns),
    /// under the name that says what it is; also what was said with the walkie-talkie. False for any
    /// other file.
    nonisolated static func keepWatchRecording(_ file: URL, metadata: [String: Any]?) -> Bool {
        guard let name = OidoWatchRecording(metadata: metadata)?.fileName ?? WalkieRecording(metadata: metadata)?.fileName else {
            log.error("a file from the watch that isn't a recording of Oído's or the walkie-talkie's")
            return false
        }
        do {
            try FileManager.default.createDirectory(at: watchFolder, withIntermediateDirectories: true)
            let destination = watchFolder.appending(path: name)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: file, to: destination)
            return true
        } catch {
            log.error("watch recording not kept: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Chunks every piece waiting from the watch, oldest first, with this phone's speech gate and under
    /// the watch's `device_id`, whether or not Oído listens here; the uploader then sends them. The
    /// walkie-talkie's go first, whole: somebody is waiting for the answer.
    func takeWatchRecordings() {
        guard !takingWatchRecordings, let spool else { return }
        takingWatchRecordings = true
        holdForWatchRecordings()
        let uploader = uploader
        Task.detached(priority: .userInitiated) { [weak self] in
            if Self.queueWalkieRecordings(into: spool) { await uploader?.wake() }
            Self.chunkWatchRecordings(into: spool)
            await uploader?.wake()
            await MainActor.run {
                guard let self else { return }
                self.takingWatchRecordings = false
                // A piece that arrived while the last one was being chunked.
                if !Self.waitingWatchRecordings().isEmpty { self.takeWatchRecordings() } else { self.releaseWhenSent(spool) }
            }
        }
    }

    private func holdForWatchRecordings() {
        sendingWatchRecordings?.cancel()
        store.holdConnectionInBackground(Self.watchHold)
        guard watchBackgroundTask == .invalid else { return }
        watchBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "oido-watch") { [weak self] in
            Self.log.notice("oido: background time ended before the watch's chunks were all sent")
            self?.releaseWatchHold()
        }
    }

    /// Waits for the spool to empty (checked at each of the uploader's reports), then lets go.
    private func releaseWhenSent(_ spool: OidoSpool) {
        sendingWatchRecordings?.cancel()
        sendingWatchRecordings = Task { [weak self] in
            for await _ in Observations({ @MainActor [weak self] in self?.upload }) where spool.count == 0 { break }
            guard !Task.isCancelled else { return }
            self?.releaseWatchHold()
        }
    }

    private func releaseWatchHold() {
        sendingWatchRecordings?.cancel()
        sendingWatchRecordings = nil
        store.releaseConnectionInBackground(Self.watchHold)
        if watchBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(watchBackgroundTask)
            watchBackgroundTask = .invalid
        }
    }

    nonisolated private static func waitingWatchRecordings() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: watchFolder.path)) ?? []
        return names.filter { OidoWatchRecording(fileName: $0) != nil || WalkieRecording(fileName: $0) != nil }.sorted()
    }

    /// True when there's something new to send.
    nonisolated private static func queueWalkieRecordings(into spool: OidoSpool) -> Bool {
        var queued = false
        for name in waitingWatchRecordings() {
            guard let recording = WalkieRecording(fileName: name) else { continue }
            let url = watchFolder.appending(path: name)
            do {
                let audio = try AVAudioFile(forReading: url)
                let seconds = Double(audio.length) / audio.processingFormat.sampleRate
                try spool.put(recording, audio: url, durationSeconds: seconds)
                queued = true
                log.notice("walkie-talkie: \(seconds, format: .fixed(precision: 1), privacy: .public) s queued")
            } catch {
                log.error("walkie-talkie recording unreadable: \(String(describing: error), privacy: .public)")
                reject(name)
            }
        }
        return queued
    }

    nonisolated private static func reject(_ name: String) {
        let rejected = watchFolder.appending(path: "rejected")
        try? FileManager.default.createDirectory(at: rejected, withIntermediateDirectories: true)
        try? FileManager.default.moveItem(at: watchFolder.appending(path: name), to: rejected.appending(path: name))
    }

    nonisolated private static func chunkWatchRecordings(into spool: OidoSpool) {
        var tried: Set<String> = []
        while let name = waitingWatchRecordings().first(where: { !tried.contains($0) && OidoWatchRecording(fileName: $0) != nil }),
              let piece = OidoWatchRecording(fileName: name) {
            tried.insert(name)
            let url = watchFolder.appending(path: name)
            let pipeline = OidoPipeline(settings: .init(deviceId: OidoWatchRecording.deviceId, source: OidoWatchRecording.source),
                                        spool: spool, makeClassifier: makeClassifier)
            do {
                let queued = try pipeline.ingest(url, startedAt: piece.startedAt, final: piece.final)
                log.notice("watch recording \(name, privacy: .public): \(queued.count, privacy: .public) chunks")
                try FileManager.default.removeItem(at: url)
            } catch {
                log.error("watch recording \(name, privacy: .public) unreadable: \(String(describing: error), privacy: .public)")
                reject(name)
            }
        }
    }
    #endif

    // MARK: Open at login (macOS)

    #if os(macOS)
    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                Self.log.error("login item: \(String(describing: error), privacy: .public)")
            }
        }
    }
    #endif
}

import AVFoundation
import HappierKit
#if os(iOS)
import ActivityKit
import MediaPlayer
#endif
import os
import SwiftUI

/// Reads a message aloud with the system voices (offline, the voices installed in Settings), one
/// sentence at a time so it can pause, skip back and forward, and change speed mid-sentence.
/// Messages are read in a queue: picking one by hand reads it alone, or with those after it (Read
/// from Here); auto read (per conversation) adds each new agent message after the others, so none cuts another off, and the
/// player can jump a whole message back or ahead.
@MainActor
@Observable
final class MessageSpeaker: NSObject {
    static let shared = MessageSpeaker()
    /// Auto read's hold on the relay connection with the app minimized (`HappierStore`).
    private static let connectionHold = "read-aloud"

    /// The Markdown of the message being read.
    private(set) var speakingText: String?
    private(set) var isPaused = false
    private(set) var sentenceIndex = 0
    private(set) var sentenceCount = 0
    /// Multiple of the voice's normal pace; kept between readings.
    private(set) var rate: Double
    /// The messages read and waiting.
    private(set) var queue = ReadAloudQueue()
    /// The conversation whose new agent messages are read as they arrive.
    private(set) var autoReadSessionId: String?
    /// The conversation a message was picked in by hand, when known.
    private(set) var pickedSessionId: String?
    @ObservationIgnored private var autoReadCursor: AutoReadCursor?
    /// Follows the auto-read conversation in the store, not on screen, so it keeps going with
    /// the app in the background.
    @ObservationIgnored private var followTask: Task<Void, Never>?
    /// Silence playing while auto read waits in the background, so iOS keeps the app running.
    @ObservationIgnored private var keepAlive: AVAudioEngine?
    /// What the Live Activity calls the reading: the auto-read conversation's title.
    @ObservationIgnored private var readingTitle = String(localized: "Reading aloud")
    @ObservationIgnored private weak var autoReadStore: HappierStore?
    /// Dictation owns audio through permission/startup, capture and its final transcription.
    /// Multiple composer windows must not release another recorder's suspension.
    @ObservationIgnored private var recordingOwners: Set<ObjectIdentifier> = []
    @ObservationIgnored private var isInBackground = false
    /// Auto read goes to sleep by itself in the background, once nothing is coming.
    @ObservationIgnored private var idle = AutoReadIdle()
    @ObservationIgnored private var idleTask: Task<Void, Never>?
    /// What a call, Siri or new headphones stopped starts again (`recover`).
    @ObservationIgnored private var recovery = ReadAloudRecovery()
    /// Set while auto read stops for being idle, so the Live Activity ends saying so.
    #if os(iOS)
    @ObservationIgnored private var activity: Activity<ReadAloudAttributes>?
    @ObservationIgnored private var requestingActivity = false
    @ObservationIgnored private var awake = UIBackgroundTaskIdentifier.invalid
    #endif

    private static let rateKey = "happier.speech.rate"
    private static let log = Logger(subsystem: "dev.happier.apple", category: "read-aloud")

    @ObservationIgnored private var synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var sentences: [String] = []
    @ObservationIgnored private var voice: AVSpeechSynthesisVoice?
    @ObservationIgnored private var currentUtterance: ObjectIdentifier?
    /// Where in the current sentence (UTF-16) the utterance started, and the word it has reached.
    @ObservationIgnored private var utteranceStart = 0
    @ObservationIgnored private var wordInUtterance = 0
    /// A speed change while paused takes effect on resume.
    @ObservationIgnored private var restartOnResume = false
    /// Raises other audio shortly after the last message (`raiseOthersSoon`).
    @ObservationIgnored private var raiseTask: Task<Void, Never>?
    #if os(iOS)
    /// Whether a video or music stopped while auto read spoke (`watchOthers`).
    @ObservationIgnored private var othersWatch: OtherAudioWatch?
    #endif
    /// The voice sample playing in Settings (`preview`), kept so its end can be told apart.
    @ObservationIgnored private var previewUtterance: AVSpeechUtterance?

    override private init() {
        let stored = UserDefaults.standard.double(forKey: Self.rateKey)
        // A little quicker than the voice's normal pace until you pick another speed.
        rate = SpeechRate.steps.contains(stored) ? stored : 1.2
        super.init()
        synthesizer.delegate = self
        installRemoteCommands()
        AppAudioSession.onRestart = { Task { @MainActor in MessageSpeaker.shared.audioSessionRestarted() } }
        watchInterruptions()
    }

    func isSpeaking(_ markdown: String) -> Bool { speakingText == markdown }

    /// Whether it's reading this message, picked by hand or in its turn (a queue's texts come trimmed).
    func isReading(_ markdown: String) -> Bool {
        guard let speakingText else { return false }
        return speakingText == markdown || speakingText == markdown.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What it's saying now.
    var sentence: String { sentenceIndex < sentenceCount && sentenceIndex < sentences.count ? sentences[sentenceIndex] : "" }

    /// Whether the window of `sessionId` shows the player (`ReadAloudQueue.showsPlayer`).
    func showsPlayer(in sessionId: String) -> Bool {
        speakingText != nil && queue.showsPlayer(in: sessionId, picked: pickedSessionId, autoRead: autoReadSessionId)
    }

    func toggle(_ markdown: String, sessionId: String? = nil) {
        guard recordingOwners.isEmpty else { return }
        if speakingText == markdown {
            stop()
        } else {
            read([.init(id: "picked:\(markdown.hashValue)", text: markdown, picked: true)], sessionId: sessionId)
        }
    }

    /// Reads these messages in a row, instead of whatever was being read. What auto read brings
    /// meanwhile comes after them.
    func read(_ blocks: [ReadAloudQueue.Block], sessionId: String?) {
        guard recordingOwners.isEmpty, let first = queue.play(blocks) else { return }
        pickedSessionId = sessionId
        if autoReadSessionId == nil { readingTitle = String(localized: "Reading aloud") }
        start(first.text)
    }

    /// Read from Here: the message and what the agent said after it, to catch up.
    func readFromHere(_ itemId: String, in sessionId: String, store: HappierStore) {
        let comesLater = autoReadSessionId == sessionId && store.sessions[sessionId]?.thinking == true
        read(ReadAloudQueue.recap(of: store.conversationItems(sessionId), from: itemId, working: store.sessions[sessionId]?.status(at: store.presenceDate()) == .working, lastComesLater: comesLater),
             sessionId: sessionId)
    }

    // MARK: Auto read

    func beginRecording(_ owner: AnyObject) {
        guard recordingOwners.insert(ObjectIdentifier(owner)).inserted else { return }
        setKeepAlive(false)
        stop()
        skipRecordingBacklog()
    }

    func endRecording(_ owner: AnyObject) {
        guard recordingOwners.contains(ObjectIdentifier(owner)) else { return }
        // Capture the final store state even if its observation callback hasn't run yet.
        skipRecordingBacklog()
        recordingOwners.remove(ObjectIdentifier(owner))
        guard recordingOwners.isEmpty else { return }
        // The microphone can leave the old synthesizer silent; recreate it before the next reply.
        renewVoice()
        if autoReadSessionId != nil { mixWithOthers() }
        setKeepAlive(needsSilence)
    }

    private func skipRecordingBacklog() {
        guard let sessionId = autoReadSessionId, let store = autoReadStore else { return }
        _ = autoReadCursor?.take(store.transcripts[sessionId]?.items ?? [], turnActive: false, recording: true)
    }

    /// Turns reading new agent messages of `sessionId` on or off; what's already there isn't read.
    func toggleAutoRead(_ sessionId: String, store: HappierStore) {
        followTask?.cancel()
        followTask = nil
        if autoReadSessionId == sessionId {
            autoReadSessionId = nil
            autoReadCursor = nil
            autoReadStore = nil
            idleTask?.cancel()
            idleTask = nil
            idle = AutoReadIdle()
            store.releaseConnectionInBackground(Self.connectionHold)
            setKeepAlive(false)
            if speakingText == nil { deactivateAudio() }
            refreshActivity()
            return
        }
        autoReadSessionId = sessionId
        autoReadStore = store
        readingTitle = store.sessions[sessionId]?.title ?? String(localized: "Reading aloud")
        autoReadCursor = AutoReadCursor(existing: store.transcripts[sessionId]?.items ?? [])
        // New messages must keep arriving with the app minimized.
        store.holdConnectionInBackground(Self.connectionHold)
        idle = AutoReadIdle()
        refreshActivity()
        followTask = Task { [weak self, weak store] in
            while !Task.isCancelled, let store {
                self?.feed(sessionId, items: store.transcripts[sessionId]?.items ?? [],
                           turnActive: store.sessions[sessionId]?.thinking ?? false)
                await withCheckedContinuation { continuation in
                    withObservationTrackingOnce {
                        _ = store.transcripts[sessionId]?.items
                        _ = store.sessions[sessionId]?.thinking
                    } onChange: {
                        continuation.resume()
                    }
                }
            }
        }
    }

    /// The app went to the background (or came back): while auto read waits for the next
    /// message, silence keeps iOS from suspending it.
    func appMovedToBackground(_ background: Bool) {
        isInBackground = background
        let wasAsleep = idle.isAsleep
        noteIdle()
        setKeepAlive(needsSilence)
        if !background {
            recover(.becameActive)
            checkVoice()
        }
        // Back in front (from the Live Activity too): auto read wakes, keeps the connection again
        // and reads what came in while it slept.
        if wasAsleep, !idle.isAsleep, let sessionId = autoReadSessionId, let store = autoReadStore {
            store.holdConnectionInBackground(Self.connectionHold)
            refreshActivity()
            feed(sessionId, items: store.transcripts[sessionId]?.items ?? [], turnActive: store.sessions[sessionId]?.thinking ?? false)
        }
    }

    /// Re-arms the idle stop after anything that changes whether there is something to read.
    private func noteIdle() {
        guard let sessionId = autoReadSessionId, let store = autoReadStore else { return }
        let now = Date().timeIntervalSince1970
        idle.note(.init(reading: speakingText != nil, waiting: queue.waiting, inBackground: isInBackground,
                        // By now's clock, not the last news': without a connection nothing is on its way.
                        working: store.sessions[sessionId]?.status() == .working,
                        awakeAnyway: store.keepsConnectionInBackground(without: Self.connectionHold)), at: now)
        idleTask?.cancel()
        idleTask = nil
        guard isInBackground, !idle.isAsleep else { return }
        // Without a deadline too, looked at now and then: an agent whose computer went off, or Oído once it
        // stops, says nothing here.
        let wait = idle.deadline.map { max(0, $0 - now) } ?? idle.limit
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.sleepIfIdle()
        }
    }

    /// Nothing to read and nothing on its way for a good while in the background: auto read goes to sleep. The
    /// silent keep-alive stops, the connection goes back to the ordinary background (suspended),
    /// and the Live Activity says it's paused; it wakes when the app comes back to the front.
    private func sleepIfIdle() {
        // As things are now: a turn may have started since the count did.
        noteIdle()
        guard let store = autoReadStore, idle.sleepIfDue(at: Date().timeIntervalSince1970) else { return }
        idleTask?.cancel()
        idleTask = nil
        setKeepAlive(false)
        store.releaseConnectionInBackground(Self.connectionHold)
        refreshActivity()
    }

    /// The conversation changed: its newly completed agent messages join the queue.
    func feed(_ sessionId: String, items: [ChatItem], turnActive: Bool) {
        // Asleep, what arrives waits: it's read on waking.
        guard autoReadSessionId == sessionId, !idle.isAsleep, var cursor = autoReadCursor else { return }
        let changes = cursor.take(items, turnActive: turnActive, recording: !recordingOwners.isEmpty)
        autoReadCursor = cursor
        // What arrives waits behind the one being read: is it still?
        if !changes.isEmpty { checkVoice() }
        defer {
            if !changes.isEmpty { refreshActivity() }
            noteIdle()
        }
        for change in changes {
            switch change {
            case .new(let block):
                if let now = queue.enqueue(block) { start(now.text) }
            case .grew(let id, let added, let text):
                // Streamed messages keep growing: the new part is read too, after what came before.
                switch queue.grow(id: id, text: text, added: added) {
                case .appendToCurrent(let more):
                    sentences += SpokenText.sentences(markdown: more)
                    sentenceCount = sentences.count
                case .started(let block):
                    start(block.text)
                case .updated, .queued:
                    break
                }
            }
        }
    }

    /// The next whole message.
    func nextBlock() {
        if let next = queue.advance() { start(next.text) } else { endReading() }
    }

    /// The previous whole message (or this one again from its start when it's the first).
    func previousBlock() {
        if let previous = queue.previous() {
            start(previous.text)
        } else if speakingText != nil {
            sentenceIndex = 0
            resumePlaying(from: 0)
        }
    }

    func togglePause() {
        guard speakingText != nil else { return }
        if isPaused {
            isPaused = false
            takeAudio()
            if restartOnResume {
                restartOnResume = false
                speakSentence(from: position)
            } else {
                synthesizer.continueSpeaking()
            }
        } else {
            isPaused = true
            synthesizer.pauseSpeaking(at: .word)
            raiseOthersSoon()
        }
        refreshActivity()
    }

    func forward() {
        guard speakingText != nil else { return }
        guard sentenceIndex + 1 < sentences.count else {
            nextBlock()
            return
        }
        sentenceIndex += 1
        resumePlaying(from: 0)
    }

    /// Like a music player: back to the start of this sentence, or to the previous one when
    /// it has barely begun.
    func back() {
        guard speakingText != nil else { return }
        if position < 12, sentenceIndex > 0 { sentenceIndex -= 1 }
        resumePlaying(from: 0)
    }

    func faster() { setRate(SpeechRate.faster(rate)) }
    func slower() { setRate(SpeechRate.slower(rate)) }

    /// Everything off (the Live Activity's stop): this reading, what waits, and auto read.
    func stopEverything() {
        if let sessionId = autoReadSessionId, let store = autoReadStore {
            toggleAutoRead(sessionId, store: store)
        }
        stop()
    }

    /// Stops reading and drops what was waiting; auto read stays on for new messages.
    func stop() {
        queue.clear()
        endReading()
    }

    private func endReading() {
        currentUtterance = nil
        synthesizer.stopSpeaking(at: .immediate)
        finish()
    }

    // MARK: Reading

    /// UTF-16 offset reached in the current sentence.
    private var position: Int { utteranceStart + wordInUtterance }

    private func start(_ markdown: String) {
        guard recordingOwners.isEmpty else { return }
        let parts = SpokenText.sentences(markdown: markdown)
        // Nothing to say (only a link, only code): what waits after it doesn't wait forever.
        guard !parts.isEmpty else { return nextBlock() }
        currentUtterance = nil
        synthesizer.stopSpeaking(at: .immediate)
        takeAudio()
        publishNowPlaying(markdown)
        sentences = parts
        voice = Self.voice(for: parts.joined(separator: " "))
        sentenceIndex = 0
        sentenceCount = parts.count
        isPaused = false
        speakingText = markdown
        speakSentence(from: 0)
        refreshActivity()
        noteIdle()
    }

    private func setRate(_ newRate: Double) {
        guard newRate != rate else { return }
        rate = newRate
        UserDefaults.standard.set(newRate, forKey: Self.rateKey)
        guard speakingText != nil else { return }
        // Picks up at the word it was saying, at the new speed.
        if isPaused {
            restartOnResume = true
        } else {
            speakSentence(from: position)
        }
    }

    private func resumePlaying(from offset: Int) {
        if isPaused { takeAudio() }
        isPaused = false
        restartOnResume = false
        speakSentence(from: offset)
    }

    private func speakSentence(from offset: Int) {
        currentUtterance = nil
        synthesizer.stopSpeaking(at: .immediate)
        guard sentenceIndex < sentences.count else {
            finish()
            return
        }
        let sentence = sentences[sentenceIndex] as NSString
        let start = min(max(offset, 0), sentence.length)
        let utterance = AVSpeechUtterance(string: sentence.substring(from: start))
        utterance.voice = voice
        utterance.rate = min(max(AVSpeechUtteranceDefaultSpeechRate * Float(rate), AVSpeechUtteranceMinimumSpeechRate),
                             AVSpeechUtteranceMaximumSpeechRate)
        utteranceStart = start
        wordInUtterance = 0
        currentUtterance = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
    }

    /// The voice for the text's language: the one picked in Settings, else the most natural one
    /// installed, in the user's region when two are as good (Mexican Spanish on an es-MX phone).
    private static func voice(for text: String) -> AVSpeechSynthesisVoice? {
        let language = SpeechLanguage.readingLanguage(for: text, allowed: readingLanguages)
        return voice(language: language)
    }

    /// Device-local choices, shared by the settings UI and every read-aloud entry point.
    static let languagesKey = "happier.speech.languages"
    static var readingLanguages: [String] {
        SpeechLanguage.readingLanguages(preferred: Locale.preferredLanguages,
            chosen: (UserDefaults.standard.string(forKey: languagesKey) ?? "").split(separator: ",").map(String.init))
    }

    static func voice(language: String) -> AVSpeechSynthesisVoice? {
        let chosen = UserDefaults.standard.string(forKey: voiceKey(language))
        guard let pick = SpeechLanguage.voice(for: language, region: Locale.current.region?.identifier,
                                              among: installedVoices(), chosen: chosen) else {
            return AVSpeechSynthesisVoice(language: language)
        }
        return AVSpeechSynthesisVoice(identifier: pick.id)
    }

    /// The installed voices, listed once off the main thread (`speechVoices()` waits on a system
    /// accessibility lock and held the main thread while reading started). Until the list is in,
    /// a reading uses the language's default voice.
    nonisolated private static let voiceList = VoiceList()

    private final class VoiceList: @unchecked Sendable {
        private let lock = NSLock()
        private var voices: [SpeechLanguage.Voice]?
        private var loading = false

        func cached() -> [SpeechLanguage.Voice]? {
            lock.withLock { voices }
        }

        func load() {
            let start = lock.withLock { () -> Bool in
                guard voices == nil, !loading else { return false }
                loading = true
                return true
            }
            guard start else { return }
            Task.detached(priority: .utility) { [self] in
                let list = MessageSpeaker.listInstalledVoices()
                lock.withLock { voices = list; loading = false }
            }
        }
    }

    /// Starts listing the voices in the background (at launch).
    nonisolated static func prepareVoices() { voiceList.load() }

    /// The voices installed on this device, without the novelty ones (Bubbles, Bad News…).
    static func installedVoices() -> [SpeechLanguage.Voice] {
        if let cached = voiceList.cached() { return cached }
        voiceList.load()
        return []
    }

    nonisolated static func listInstalledVoices() -> [SpeechLanguage.Voice] { SpeechLanguage.installedVoices() }

    /// The voice picked in Settings for a language (nil: the most natural one installed).
    static func voiceKey(_ language: String) -> String { "happier.speech.voice.\(language)" }

    /// Plays a short sample in a voice, for picking one.
    func preview(_ voice: AVSpeechSynthesisVoice?, language: String) {
        guard recordingOwners.isEmpty else { return }
        if speakingText != nil { stop() }
        synthesizer.stopSpeaking(at: .immediate)
        let sample = language == "es" ? "Hola, así sueno cuando leo tus mensajes." : "Hi, this is how I sound reading your messages."
        takeAudio()
        let utterance = AVSpeechUtterance(string: sample)
        utterance.voice = voice
        utterance.rate = min(max(AVSpeechUtteranceDefaultSpeechRate * Float(rate), AVSpeechUtteranceMinimumSpeechRate),
                             AVSpeechUtteranceMaximumSpeechRate)
        currentUtterance = nil
        previewUtterance = utterance
        synthesizer.speak(utterance)
    }

    fileprivate func finished(_ utterance: ObjectIdentifier) {
        if let preview = previewUtterance, utterance == ObjectIdentifier(preview) {
            // A voice sample is over: other audio comes back up unless a reading holds the session.
            previewUtterance = nil
            if speakingText == nil { releaseAudio() }
            return
        }
        // A sentence cut short by a skip or a speed change also ends; only the current one counts.
        guard utterance == currentUtterance else { return }
        sentenceIndex += 1
        if sentenceIndex < sentences.count {
            speakSentence(from: 0)
        } else if let next = queue.advance() {
            // This message is done; the next one waiting starts.
            start(next.text)
        } else {
            finish()
        }
    }

    fileprivate func reached(_ location: Int, in utterance: ObjectIdentifier) {
        guard utterance == currentUtterance else { return }
        wordInUtterance = location
    }

    private func finish() {
        currentUtterance = nil
        speakingText = nil
        isPaused = false
        restartOnResume = false
        sentences = []
        sentenceIndex = 0
        sentenceCount = 0
        #if os(iOS)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #endif
        releaseAudio()
        refreshActivity()
        noteIdle()
    }

    // MARK: Live Activity

    /// Shows what's being read on the Dynamic Island and the Lock Screen, while reading or while
    /// auto read waits for the next message; gone once both are over.
    private func refreshActivity() {
        #if os(iOS)
        guard speakingText != nil || autoReadSessionId != nil else {
            if let activity {
                self.activity = nil
                // ActivityKit's handles are safe to use from any task.
                nonisolated(unsafe) let ending = activity
                Task { await ending.end(nil, dismissalPolicy: .immediate) }
            }
            return
        }
        if idle.isAsleep {
            let asleep = ActivityContent(state: ReadAloudAttributes.ContentState(
                title: String(localized: "Auto-read paused"),
                snippet: String(localized: "Nothing new to read for a while. Open Happier to resume."),
                isSpeaking: false, isPaused: true, waiting: 0, autoRead: true), staleDate: nil)
            if let activity {
                nonisolated(unsafe) let current = activity
                Task { await current.update(asleep) }
            }
            return
        }
        let state = ReadAloudAttributes.ContentState(
            title: readingTitle,
            snippet: String((sentences.first ?? "").prefix(120)),
            isSpeaking: speakingText != nil,
            isPaused: isPaused,
            waiting: queue.waiting,
            autoRead: autoReadSessionId != nil)
        let content = ActivityContent(state: state, staleDate: nil)
        if let activity {
            nonisolated(unsafe) let current = activity
            Task { await current.update(content) }
        } else if !requestingActivity {
            // Requesting it is slow the first time (it held the first press of the microphone for
            // up to a second): it's asked for off the main thread, and the latest state is applied
            // once it exists.
            requestingActivity = true
            Task.detached(priority: .userInitiated) {
                let created: Activity<ReadAloudAttributes>? = ActivityAuthorizationInfo().areActivitiesEnabled
                    ? try? Activity.request(attributes: ReadAloudAttributes(), content: content)
                    : nil
                nonisolated(unsafe) let handle = created
                await MainActor.run {
                    MessageSpeaker.shared.activityRequested(handle)
                }
            }
        }
        #endif
    }

    #if os(iOS)
    /// The Live Activity asked for in `refreshActivity` exists (or couldn't be made): keep it if
    /// reading is still on, and bring it to the current state.
    fileprivate func activityRequested(_ created: Activity<ReadAloudAttributes>?) {
        requestingActivity = false
        guard let created else { return }
        activity = created
        refreshActivity() // Ends it again when reading stopped meanwhile.
    }
    #endif

    /// Reading no longer holds the session. Safe while dictating or with Oído on: the session
    /// stays as they need it and switches off only once nothing uses it.
    private func deactivateAudio() {
        #if os(iOS)
        AppAudioSession.end(by: self)
        noteForOthers("end")
        #endif
    }

    /// Plays with the silent switch on and the app minimized, through the app's one session
    /// (`AppAudioSession`), so it keeps Oído's mic and stays off a TV picked for AirPlay. Music or a
    /// video goes on, lower, until the reading ends or pauses (`raiseOthersSoon`); with Oído
    /// listening it stays at its own volume (`AudioSessionPlan.resolve`).
    private func takeAudio() {
        raiseTask?.cancel()
        #if os(iOS)
        watchOthers()
        _ = try? AppAudioSession.begin(.reading(ducksOthers: true), by: self)
        noteForOthers("read")
        #endif
    }

    #if os(iOS)
    /// Auto read is about to speak: notes whether other audio stops meanwhile, until five seconds
    /// after it's done (other audio is raised after one), and saves it for `happier diagnostics pull`
    /// when it did. Asked off the main thread: the audio system answers.
    private func watchOthers() {
        guard othersWatch == nil, let store = autoReadStore else { return }
        let watch = OtherAudioWatch(othersPlaying: AVAudioSession.sharedInstance().isOtherAudioPlaying)
        othersWatch = watch
        Task {
            var silent = 0
            while silent < 10 {
                try? await Task.sleep(for: .milliseconds(500))
                let playing = await Task.detached { AVAudioSession.sharedInstance().isOtherAudioPlaying }.value
                watch.sample(othersPlaying: playing, at: watch.seconds)
                silent = speakingText == nil || isPaused ? silent + 1 : 0
            }
            othersWatch = nil
            if let report = watch.report() { await store.saveDeviceDiagnostic(report, kind: .diagnostic, origin: MetricKitReports.origin()) }
        }
    }

    private func noteForOthers(_ step: String) {
        guard let othersWatch else { return }
        othersWatch.note(AppAudioSession.step(step, at: othersWatch.seconds))
    }
    #endif

    /// Nothing is being read any more. Auto read keeps the session for the next message.
    private func releaseAudio() {
        if autoReadSessionId == nil { deactivateAudio() } else { raiseOthersSoon() }
    }

    /// Other audio comes back up a moment after the last message (or a pause), so a reply that
    /// arrives in pieces doesn't make it go up and down between them.
    private func raiseOthersSoon() {
        #if os(iOS)
        raiseTask?.cancel()
        raiseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, self.speakingText == nil || self.isPaused, self.previewUtterance == nil else { return }
            // The utterance paused in the session doesn't outlive it.
            self.restartOnResume = self.isPaused
            guard self.autoReadSessionId != nil else { return self.deactivateAudio() }
            self.holdAppAwake()
            if !self.mixWithOthers() { self.letAppSleep() }
        }
        #endif
    }

    /// The audio session restarted (`AppAudioSession.onRestart`): the silence that keeps auto read
    /// alive in the background, and a sentence being read, stopped with it.
    private func audioSessionRestarted() {
        #if os(iOS)
        noteForOthers("raise")
        #endif
        if keepAlive != nil { renewSilence() }
        letAppSleep()
        if speakingText != nil, !isPaused { speakSentence(from: position) }
    }

    // MARK: After a call

    /// Calls, Siri, alarms, media services reset and headphones that come or go (`ReadAloudRecovery`).
    private func watchInterruptions() {
        #if os(iOS)
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in MessageSpeaker.shared.recover(type == .began ? .interruptionBegan : .interruptionEnded) }
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { _ in
            Task { @MainActor in MessageSpeaker.shared.recover(.servicesReset) }
        }
        // Posted by any engine (the microphone's too). Handled later, never where it's posted: letting go of
        // the engine there can deadlock.
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { note in
            guard let engine = note.object as? AVAudioEngine else { return }
            let stopped = ObjectIdentifier(engine)
            Task { @MainActor in
                let speaker = MessageSpeaker.shared
                guard speaker.keepAlive.map(ObjectIdentifier.init) == stopped else { return }
                speaker.recover(.silenceStopped)
            }
        }
        #endif
    }

    /// Starts again what `event` stopped. A take has its own (`endRecording`).
    private func recover(_ event: ReadAloudRecovery.Event) {
        let action = recovery.handle(event)
        guard action != .none, recordingOwners.isEmpty else { return }
        if action == .restart {
            // Where it was: a new voice starts counting from zero.
            let reached = position
            renewVoice()
            if speakingText != nil {
                reportStopped(event)
                restartOnResume = isPaused
                if !isPaused {
                    takeAudio()
                    speakSentence(from: reached)
                }
            } else if autoReadSessionId != nil {
                mixWithOthers()
            }
        }
        if needsSilence { renewSilence() }
    }

    /// A voice that stopped without a word keeps everything after it waiting. Looked at when there's more to
    /// read and on coming back to the app.
    private func checkVoice() {
        guard let stopped = currentUtterance, !isPaused, !synthesizer.isSpeaking else { return }
        Task {
            // One that has just ended is on its way to `finished`, and a voice used for the first time takes
            // a second or two to load, silent meanwhile.
            try? await Task.sleep(for: .seconds(4))
            guard currentUtterance == stopped, !isPaused, !synthesizer.isSpeaking else { return }
            recover(.voiceFoundStopped)
        }
    }

    /// A synthesizer whose sound was taken from it can stay silent for good.
    private func renewVoice() {
        synthesizer.delegate = nil
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        previewUtterance = nil
    }

    /// For `happier diagnostics pull`: a message was cut short, by what, and how many were waiting.
    private func reportStopped(_ event: ReadAloudRecovery.Event) {
        Self.log.notice("reading aloud stopped and starts again: \(event.rawValue, privacy: .public)")
        #if os(iOS)
        guard let store = autoReadStore else { return }
        let report: JSONValue = ["kind": "readAloudStopped", "after": .string(event.rawValue),
                                 "waiting": .number(Double(queue.waiting)), "inBackground": .bool(isInBackground)]
        guard let data = try? JSONEncoder().encode(report) else { return }
        Task { await store.saveDeviceDiagnostic(data, kind: .diagnostic, origin: MetricKitReports.origin()) }
        #endif
    }

    /// While the session restarts nothing plays, and in the background iOS would suspend the app.
    private func holdAppAwake() {
        #if os(iOS)
        guard isInBackground, awake == .invalid else { return }
        awake = UIApplication.shared.beginBackgroundTask(withName: "audio-session-restart") { [weak self] in
            MainActor.assumeIsolated { self?.letAppSleep() }
        }
        #endif
    }

    private func letAppSleep() {
        #if os(iOS)
        guard awake != .invalid else { return }
        UIApplication.shared.endBackgroundTask(awake)
        awake = .invalid
        #endif
    }

    /// Keeps the session leaving other audio alone. Returns whether it restarts for that.
    @discardableResult
    private func mixWithOthers() -> Bool {
        guard recordingOwners.isEmpty else { return false }
        #if os(iOS)
        return (try? AppAudioSession.begin(.reading(ducksOthers: false), by: self)) ?? false
        #else
        return false
        #endif
    }

    /// Whether auto read is waiting in the background, where only sound keeps the app running.
    private var needsSilence: Bool { isInBackground && autoReadSessionId != nil && !idle.isAsleep }

    private func renewSilence() {
        setKeepAlive(false)
        setKeepAlive(true)
    }

    /// Silent audio while waiting in the background: iOS keeps an app running only while it plays.
    private func setKeepAlive(_ on: Bool) {
        #if os(iOS)
        if !on || !recordingOwners.isEmpty {
            keepAlive?.stop()
            keepAlive = nil
            return
        }
        guard keepAlive == nil else { return }
        // Still on from the last message while other audio waits to come back up (`raiseOthersSoon`).
        if speakingText == nil, !AppAudioSession.isHeld(by: self) { mixWithOthers() }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100) else { return }
        silence.frameLength = silence.frameCapacity
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            player.scheduleBuffer(silence, at: nil, options: .loops)
            player.play()
            keepAlive = engine
        } catch {
            // iOS will suspend the app: nothing more is read until it comes back to the front.
            Self.log.error("auto read can't stay awake in the background: \(String(describing: error), privacy: .public)")
            keepAlive = nil
        }
        #endif
    }

    // MARK: Lock Screen and Control Center

    private func publishNowPlaying(_ markdown: String) {
        #if os(iOS)
        let firstLine = SpokenText.sentences(markdown: markdown).first ?? ""
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: String(firstLine.prefix(80)),
            MPMediaItemPropertyArtist: "Happier",
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
        #endif
    }

    /// Play/pause and previous/next message from the Lock Screen, Control Center and headphones.
    private func installRemoteCommands() {
        #if os(iOS)
        let center = MPRemoteCommandCenter.shared()
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self, self.speakingText != nil else { return .noActionableNowPlayingItem }
            self.togglePause()
            return .success
        }
        center.playCommand.addTarget { [weak self] _ in
            guard let self, self.speakingText != nil, self.isPaused else { return .commandFailed }
            self.togglePause()
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self, self.speakingText != nil, !self.isPaused else { return .commandFailed }
            self.togglePause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self, self.speakingText != nil else { return .noActionableNowPlayingItem }
            self.nextBlock()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self, self.speakingText != nil else { return .noActionableNowPlayingItem }
            self.previousBlock()
            return .success
        }
        #endif
    }
}

extension MessageSpeaker: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        let location = characterRange.location
        Task { @MainActor in self.reached(location, in: id) }
    }
}

/// The reading, in one line above the composer while a message is read aloud: play/pause, what it's saying,
/// the speed and close; a thin line shows the progress. Touching it brings out the rest: previous message,
/// back a sentence, forward a sentence, next message, slower and faster.
struct SpeechControls: View {
    @State private var speaker = MessageSpeaker.shared
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                control(speaker.isPaused ? "Play" : "Pause", systemImage: speaker.isPaused ? "play.fill" : "pause.fill") { speaker.togglePause() }
                    .font(.title3)
                Button {
                    AppHaptics.light()
                    withAnimation(.smooth(duration: 0.25)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: speaker.sentence).font(.subheadline.weight(.medium)).lineLimit(1)
                            if speaker.queue.waiting > 0 {
                                Text("\(speaker.queue.waiting) more after this").font(.caption2).foregroundStyle(.secondary).contentTransition(.numericText())
                            }
                        }
                        Spacer(minLength: 0)
                        Text(SpeechRate.label(speaker.rate))
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                            .accessibilityLabel(Text("Speed \(SpeechRate.label(speaker.rate))"))
                    }
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityHint(expanded ? "Hides the rest of the controls" : "Shows the rest of the controls")
                control("Stop Reading", systemImage: "xmark") { speaker.stop() }
                    .foregroundStyle(.secondary)
            }
            if expanded {
                HStack(spacing: 0) {
                    control("Previous Message", systemImage: "backward.end.fill") { speaker.previousBlock() }
                    control("Back", systemImage: "backward.fill") { speaker.back() }
                    control("Forward", systemImage: "forward.fill") { speaker.forward() }
                    control("Next Message", systemImage: "forward.end.fill") { speaker.nextBlock() }
                        .disabled(!speaker.queue.hasNext)
                    control("Slower", systemImage: "tortoise.fill") { speaker.slower() }
                        .disabled(speaker.rate <= SpeechRate.steps.first!)
                    control("Faster", systemImage: "hare.fill") { speaker.faster() }
                        .disabled(speaker.rate >= SpeechRate.steps.last!)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) {
            GeometryReader { proxy in
                let fraction = speaker.sentenceCount > 0 ? Double(speaker.sentenceIndex + 1) / Double(speaker.sentenceCount) : 0
                Capsule()
                    .fill(Color.userBubble)
                    .frame(width: proxy.size.width * fraction, height: 2)
                    .animation(.smooth, value: fraction)
            }
            .frame(height: 2)
            .padding(.horizontal, 22)
            .accessibilityHidden(true)
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 23, style: .continuous))
        .padding(.horizontal, 12)
        .animation(.smooth(duration: 0.2), value: speaker.rate)
        .sensoryFeedback(.selection, trigger: speaker.rate)
    }

    private func control(_ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(minWidth: 36, maxWidth: expanded && systemImage != "xmark" && systemImage != "pause.fill" && systemImage != "play.fill" ? .infinity : 36, minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .contentTransition(.symbolEffect(.replace))
        .accessibilityLabel(Text(title))
    }
}

/// The toolbar's auto read switch, beside the usage ring: reads each new agent message of this
/// conversation as it arrives, queued after the one being read.
struct AutoReadButton: View {
    let sessionId: String
    /// The conversation's bubble color, shown while on.
    var color: Color = .userBubble
    @State private var speaker = MessageSpeaker.shared
    @Environment(HappierStore.self) private var store

    private var on: Bool { speaker.autoReadSessionId == sessionId }

    var body: some View {
        Button {
            AppHaptics.light()
            speaker.toggleAutoRead(sessionId, store: store)
        } label: {
            Label(on ? "Stop Reading New Messages" : "Read New Messages Aloud",
                  systemImage: on ? "speaker.wave.2.fill" : "speaker.wave.2")
        }
        .tint(on ? color : nil)
        .symbolEffect(.variableColor.iterative, isActive: on && speaker.speakingText != nil)
        .help(on ? "Stop reading new messages aloud" : "Read each new message aloud as it arrives")
    }
}

import HappierKit
import os
import SwiftUI
import UIKit

private let log = Logger(subsystem: "dev.happier.apple", category: "keyboard")

/// The keyboard's state: the app's last status, and typing its takes into the field.
@MainActor
@Observable
final class KeyboardModel {
    /// What the keyboard offers now.
    enum Face: Equatable {
        /// Without Full Access there's no way to hear from the app.
        case noAccess
        /// Nothing of ours in the field: dictate, or tell the AI what to write.
        case start
        case dictating
        case asking
        case writing
        /// The field has what was dictated: the AI can work on it.
        case dictated
        /// The field has what the AI wrote.
        case written
    }

    private(set) var status: DictationKeyboard.Status?
    private(set) var hasFullAccess = false
    /// No system globe below the keyboard (Home-button iPhones, some iPads): the keyboard shows one.
    private(set) var needsGlobe = false
    /// The field's return key, as the app asked for it; nil for a plain return.
    private(set) var returnTitle: String?
    /// Waiting for the app to answer a command (or to come up after being opened).
    private(set) var waiting = false
    /// The field's key (send, search…) was tapped with words still on their way: it's pressed once
    /// they're in the field.
    private(set) var returning = false
    /// The space bar is held: the keyboard is a trackpad for the cursor.
    private(set) var trackpad = false
    /// The keyboard's width, for its layout (the iPad's floating keyboard is narrow).
    private(set) var width: CGFloat = 375
    /// The text of ours in the field: nil, as dictated, or written by the AI.
    private(set) var draftFace: Face?
    private(set) var canUndo = false
    /// How loud the voice has been in this take, newest last.
    private(set) var levels: [Float] = []
    /// Why something didn't work, for a few seconds.
    private(set) var notice: String?

    /// Weak: the SwiftUI view keeps the model, and a status notification can still arrive after
    /// the system let go of the keyboard; there's no field to type in then.
    @ObservationIgnored private weak var controller: KeyboardViewController?
    @ObservationIgnored private var channel: DictationKeyboard.Channel?
    @ObservationIgnored private var observers: [DictationKeyboard.Observer] = []
    @ObservationIgnored private var typing = KeyboardTyping()
    @ObservationIgnored private var fallback: Task<Void, Never>?
    @ObservationIgnored private var givingUp: Task<Void, Never>?
    @ObservationIgnored private var noticeEnds: Task<Void, Never>?
    @ObservationIgnored private var returnWhenDone = KeyboardReturnWhenDone()
    @ObservationIgnored private var pressing: Task<Void, Never>?
    /// Our own edits take a moment to reach what the field reports; it's read once they have.
    @ObservationIgnored private var settling: Task<Void, Never>?
    /// The text before the cursor while delete is held: the field reports it late.
    @ObservationIgnored private var deleting: String?
    /// The tap that went to Happier to turn the microphone on: what it asked for starts once back.
    @ObservationIgnored private var autoStart = KeyboardAutoStart()
    private static let typingKey = "keyboard.typing"
    private static let autoStartKey = "keyboard.autoStart"

    init(controller: KeyboardViewController) {
        self.controller = controller
    }

    var listening: Bool { status?.isListening() ?? false }
    var microphoneOn: Bool { status?.microphoneOn() ?? false }
    var hasDraft: Bool { draftFace != nil }

    var face: Face {
        if !hasFullAccess { return .noAccess }
        if let status {
            let asked = status.kind != nil
            // From the moment its last words are being heard, a message is on its way.
            if status.isWriting() || (asked && status.isListening() && status.phase == .finishing) { return .writing }
            if status.isListening() { return asked ? .asking : .dictating }
        }
        return draftFace ?? .start
    }

    func laidOut(width: CGFloat, needsGlobe: Bool) {
        if width > 0, abs(width - self.width) > 0.5 { self.width = width }
        if needsGlobe != self.needsGlobe { self.needsGlobe = needsGlobe }
    }

    func appeared() {
        guard let controller else { return }
        hasFullAccess = controller.hasFullAccess
        needsGlobe = controller.needsInputModeSwitchKey
        fieldChanged()
        guard hasFullAccess else { return }
        if channel == nil { channel = DictationKeyboard.Channel() }
        if let data = UserDefaults.standard.data(forKey: Self.typingKey),
           let saved = try? JSONDecoder().decode(KeyboardTyping.self, from: data) {
            typing = saved
        }
        if let data = UserDefaults.standard.data(forKey: Self.autoStartKey),
           let saved = try? JSONDecoder().decode(KeyboardAutoStart.self, from: data) {
            autoStart = saved
        }
        observers = [
            DictationKeyboard.observe(DictationKeyboard.statusNotification) { [weak self] in self?.statusChanged() },
            DictationKeyboard.observe(DictationKeyboard.levelNotification) { [weak self] in self?.levelChanged() },
        ]
        showDraft()
        // A field just come back to reports its text a moment later.
        settle()
        statusChanged()
        restartLeftTake()
    }

    /// Back with the app still recording a take this keyboard left (it closed mid-take and the
    /// finish didn't arrive): the keyboard would show it listening and type nothing. That take ends
    /// and a new one starts, typing here.
    private func restartLeftTake() {
        guard let status, status.isListening(), typing.hasLeft(take: status.take) else { return }
        log.notice("back with a left take still recording: finishing it and starting a new one")
        autoStart.opened(for: status.kind == nil ? .start : .ask, waitingOut: status.take)
        saveAutoStart()
        send(.init(action: status.kind == nil ? .finish : .cancel))
    }

    /// The keyboard went away (another field's keyboard, the app closed, the message sent): a take
    /// still listening ends, so it doesn't record on with no field to type into.
    func disappeared() {
        let busy = listening || status?.isWriting() == true
        if busy, let take = status?.take {
            log.notice("keyboard closed mid-take: ending it")
            // Nothing the AI was told is in the field yet, and there's no field left to write it in.
            send(.init(action: status?.kind == nil ? .finish : .cancel))
            typing.leave(take: take)
            saveTyping()
        }
        observers = []
        fallback?.cancel()
        dontReturn()
        settling?.cancel()
        settling = nil
        stopWaiting()
    }

    func fieldChanged() {
        guard let proxy else { return }
        let title: String? = switch proxy.returnKeyType {
        case .go: String(localized: "go")
        case .search, .google, .yahoo: String(localized: "search")
        case .send: String(localized: "send")
        case .done: String(localized: "done")
        case .next: String(localized: "next")
        case .join: String(localized: "join")
        default: nil
        }
        if title != returnTitle { returnTitle = title }
    }

    // MARK: The main keys

    func dictate() { ask(for: .start) }

    /// Starts a take said to the AI: what to write, or what to change in the text of ours.
    func ask() { ask(for: .ask) }

    /// Has the text of ours changed as `change` says; with none, made into a message again from what it says.
    func rewrite(_ change: String?) { ask(for: .rewrite, change: change) }

    /// The take has been said.
    func done() { send(.init(action: .finish)) }

    func undo() {
        guard let proxy, let edit = typing.undo(before: proxy.documentContextBeforeInput, after: proxy.documentContextAfterInput) else { return }
        apply(edit)
    }

    private func ask(for action: DictationKeyboard.Command.Action, change: String? = nil) {
        guard hasFullAccess, let channel else {
            log.notice("tapped without Full Access")
            return
        }
        dismissNotice()
        let current = channel.readStatus()
        log.notice("\(action.rawValue, privacy: .public) tapped: app \(current.map { "\($0.phase.rawValue) on=\($0.microphoneOn())" } ?? "silent", privacy: .public)")
        guard current?.isListening() != true, current?.isWriting() != true else { return statusChanged() }
        guard current?.microphoneOn() == true else { return open(for: action, change: change) }
        perform(action, change: change)
        // No answer (the app was killed since its last heartbeat): open it instead.
        let sent = current?.take
        fallback?.cancel()
        fallback = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, !Task.isCancelled, self.waiting, self.status?.take == sent, !self.listening else { return }
            self.open(for: action, change: change)
        }
    }

    private func perform(_ action: DictationKeyboard.Command.Action, change: String?) {
        let draft = action == .start ? nil : typing.draftInField(before: proxy?.documentContextBeforeInput, after: proxy?.documentContextAfterInput)
        if action == .rewrite, draft == nil { return checkDraft() }
        send(.init(action: action, draft: draft, change: change))
    }

    func turnMicrophoneOff() { send(.init(action: .endStandby)) }

    // MARK: The other keys

    func space() { proxy?.insertText(" ") }

    /// Return, or the field's own key. With words still on their way the key waits for them, so
    /// "send" in the middle of a take is Done and then send.
    func newline() {
        guard returnTitle != nil, let status, listening || status.isWriting(), let proxy else { return pressReturn() }
        guard !returning else { return }
        returnWhenDone.tapped(during: status.take, field: KeyboardField.identifier(of: proxy))
        returning = true
        if listening, status.phase != .finishing { done() }
    }

    /// The take is over, its words in the field: the key that waited for them is pressed, unless they
    /// didn't make it.
    private func returnIfDone(_ status: DictationKeyboard.Status) {
        guard returnWhenDone.isWaiting, let proxy else { return }
        let press = returnWhenDone.shouldPress(status, field: KeyboardField.identifier(of: proxy))
        guard !returnWhenDone.isWaiting else { return }
        guard press, !status.text.isEmpty || proxy.hasText else { return dontReturn() }
        pressing?.cancel()
        pressing = Task { [weak self] in
            // The last words reach the field a moment after they're typed.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            log.notice("the take is in the field: pressing its key")
            self?.pressReturn()
        }
    }

    private func dontReturn() {
        pressing?.cancel()
        pressing = nil
        returnWhenDone.cancel()
        if returning { returning = false }
    }

    private func pressReturn() {
        dontReturn()
        proxy?.insertText("\n")
        // A send key: the app takes the text and empties the field a moment later.
        guard proxy?.returnKeyType == .send else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            self?.checkMessageSent()
            self?.textChanged()
        }
    }

    /// The field emptied under the take's words: the message went out. The take ends there and the
    /// app starts a new one, so what's said next is typed from scratch, never the sent words again.
    func checkMessageSent() {
        guard let proxy, !proxy.hasText, let status, status.isListening(),
              typing.messageSent(take: status.take) else { return }
        log.notice("message sent mid-take: starting a new take")
        saveTyping()
        send(.init(action: .next))
    }

    func deleteBackward() {
        // About to go out: delete calls that off, and the text stays to be read first.
        guard !returning else { return dontReturn() }
        stopForEditing()
        proxy?.deleteBackward()
    }

    /// Delete, held: takes the last word; false when there's nothing left to delete.
    func deleteWord() -> Bool {
        guard let proxy, proxy.hasText else { return false }
        var before = deleting ?? ""
        if before.isEmpty { before = proxy.documentContextBeforeInput ?? "" }
        // A field that doesn't say what's before the cursor: a letter at a time.
        let count = max(KeyboardCursor.lastWordLength(in: before), 1)
        for _ in 0..<count { proxy.deleteBackward() }
        deleting = String(before.dropLast(count))
        tick.selectionChanged()
        return true
    }

    func deleteReleased() { deleting = nil }

    /// Deleting or moving the cursor mid-dictation: you're fixing the text, so the take stops and
    /// types nothing more (it would keep writing over what you're fixing). What's said to the AI
    /// isn't in the field, and goes on.
    private func stopForEditing() {
        guard listening, status?.kind == nil, let take = status?.take else { return }
        log.notice("edited while dictating: finishing the take")
        send(.init(action: .finish))
        typing.leave(take: take)
        saveTyping()
    }

    var globeTarget: UIInputViewController? { controller }

    private var proxy: (any UITextDocumentProxy)? { controller?.textDocumentProxy }

    // MARK: Trackpad

    @ObservationIgnored private lazy var tick = UISelectionFeedbackGenerator()

    func trackpadBegan() {
        dontReturn()
        stopForEditing()
        trackpad = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        tick.prepare()
    }

    func trackpadEnded() { trackpad = false }

    func moveCursor(by characters: Int) {
        proxy?.adjustTextPosition(byCharacterOffset: characters)
        tick.selectionChanged()
    }

    func moveLine(_ direction: KeyboardCursor.Direction) {
        guard let proxy else { return }
        let offset = KeyboardCursor.lineOffset(
            direction,
            before: proxy.documentContextBeforeInput ?? "",
            after: proxy.documentContextAfterInput ?? "",
            lineLength: lineLength
        )
        guard offset != 0 else { return }
        proxy.adjustTextPosition(byCharacterOffset: offset)
        tick.selectionChanged()
    }

    /// About how many characters fit on a line of the field: the keyboard can't see the field's
    /// layout, so this assumes it spans the screen, less its margins, in the 17-point system font.
    private var lineLength: Int {
        let width = (controller?.view.bounds.width ?? 390) - 40
        return max(Int(width / 8.4), 12)
    }

    // MARK: The text of ours

    /// The field's text changed: by us, the user, or the app sending it.
    func textChanged() {
        if settling == nil { checkDraft() }
    }

    private func checkDraft() {
        guard let proxy else { return }
        // While a take types, the draft is on its way.
        if !(listening && status?.kind == nil) {
            typing.checkDraft(before: proxy.documentContextBeforeInput, after: proxy.documentContextAfterInput,
                              hasText: proxy.hasText, field: KeyboardField.identifier(of: proxy))
        }
        saveTyping()
        showDraft()
    }

    private func showDraft() {
        let face: Face? = typing.draft.map { $0.isWritten ? .written : .dictated }
        if face != draftFace { draftFace = face }
        let canUndo = typing.draft?.canUndo ?? false
        if canUndo != self.canUndo { self.canUndo = canUndo }
    }

    private func apply(_ edit: KeyboardTextSync.Edit) {
        guard let proxy else { return }
        if edit.forward > 0 {
            proxy.adjustTextPosition(byCharacterOffset: edit.forward)
            // Moving the cursor takes effect later than typing does.
            Task {
                try? await Task.sleep(for: .milliseconds(80))
                Self.type(edit, in: proxy)
            }
        } else {
            Self.type(edit, in: proxy)
        }
        saveTyping()
        showDraft()
        settle()
    }

    /// Reads the field again once what it reports is up to date.
    private func settle() {
        settling?.cancel()
        settling = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.settling = nil
            self.checkDraft()
            self.startWhatWasTapped()
        }
    }

    private static func type(_ edit: KeyboardTextSync.Edit, in proxy: any UITextDocumentProxy) {
        for _ in 0..<edit.delete { proxy.deleteBackward() }
        if !edit.insert.isEmpty { proxy.insertText(edit.insert) }
    }

    // MARK: The app

    private func open(for action: DictationKeyboard.Command.Action, change: String?) {
        autoStart.opened(for: action, change: change)
        saveAutoStart()
        wait()
        channel?.send(.init(action: .microphone))
        if controller?.openApp(DictationKeyboard.openURL) != true { giveUp() }
    }

    private func send(_ command: DictationKeyboard.Command) {
        if [.start, .ask, .rewrite, .finish, .next].contains(command.action) { wait() } else { stopWaiting() }
        channel?.send(command)
    }

    /// The keys wait for the app no longer than it would act on a command: past that nothing is
    /// coming, and they'd stay spinning, unable to be tapped again.
    private func wait() {
        waiting = true
        givingUp?.cancel()
        givingUp = Task { [weak self] in
            try? await Task.sleep(for: .seconds(DictationKeyboard.Command.lifetime))
            if !Task.isCancelled { self?.giveUp() }
        }
    }

    private func stopWaiting() {
        givingUp?.cancel()
        if waiting { waiting = false }
    }

    private func giveUp() {
        guard waiting else { return }
        log.error("Happier didn't answer")
        stopWaiting()
        dontReturn()
        show(String(localized: "Happier didn’t answer. Tap again, or open Happier first."))
    }

    private func levelChanged() {
        guard listening, let level = channel?.readLevel() else { return }
        levels.append(level)
        if levels.count > 90 { levels.removeFirst(levels.count - 90) }
    }

    private func statusChanged() {
        guard let status = channel?.readStatus() else { return }
        let last = self.status
        if status.take != last?.take { levels = [] }
        if status != last { self.status = status }
        if status.isListening() || status.isWriting() || status.final || status.phase == .off { stopWaiting() }
        // Told once, as it happens: the status keeps it until the next take.
        if let error = status.error, last?.error != error || last?.take != status.take, last != nil || autoStart.requested != nil {
            show(error)
        }
        typeTake(status)
        returnIfDone(status)
        startWhatWasTapped()
    }

    /// Back from Happier, which turned the microphone on for the tap that opened it.
    private func startWhatWasTapped() {
        // What's asked about the text of ours waits until the field reports it.
        guard let status, settling == nil || (autoStart.action != .rewrite && draftFace == nil) else { return }
        let hadRequest = autoStart.requested != nil
        if autoStart.shouldStart(microphoneOn: status.microphoneOn(), listening: status.isListening(), take: status.take) {
            log.notice("back from Happier with the microphone on: starting what was tapped")
            perform(autoStart.action ?? .start, change: autoStart.change)
        }
        if hadRequest { saveAutoStart() }
    }

    private func typeTake(_ status: DictationKeyboard.Status) {
        guard let proxy else { return }
        checkMessageSent()
        let tookOver = typing.userTookOver
        let edit = typing.edit(for: status, before: proxy.documentContextBeforeInput, after: proxy.documentContextAfterInput,
                               returnTypesALine: (proxy.returnKeyType ?? .default) == .default)
        if typing.userTookOver != tookOver {
            // The user tapped into the text and edited it: the take stops, so it neither types into
            // their fix nor hears on for a field it no longer writes to.
            log.notice("field edited while listening: finishing the take")
            dontReturn()
            saveTyping()
            showDraft()
            if listening { send(.init(action: .finish)) }
            return
        }
        guard let edit else { return showDraft() }
        if status.final {
            apply(edit)
        } else {
            Self.type(edit, in: proxy)
            saveTyping()
        }
    }

    private func show(_ error: String) {
        notice = error
        noticeEnds?.cancel()
        noticeEnds = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    func dismissNotice() {
        noticeEnds?.cancel()
        notice = nil
    }

    private func saveAutoStart() {
        if let data = try? JSONEncoder().encode(autoStart) {
            UserDefaults.standard.set(data, forKey: Self.autoStartKey)
        }
    }

    private func saveTyping() {
        if let data = try? JSONEncoder().encode(typing) {
            UserDefaults.standard.set(data, forKey: Self.typingKey)
        }
    }
}

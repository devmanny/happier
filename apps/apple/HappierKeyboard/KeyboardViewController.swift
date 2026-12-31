import HappierKit
import os
import SwiftUI
import UIKit

private let log = Logger(subsystem: "dev.happier.apple", category: "keyboard")

/// The dictation keyboard: a microphone button, the words appearing in the text field as they're
/// heard, a button that has a message written from what you say, and the keys you still need (globe,
/// space, delete, return). The app does the listening (`DictationKeyboard`); this types what it
/// publishes.
final class KeyboardViewController: UIInputViewController {
    private lazy var model = KeyboardModel(controller: self)

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: KeyboardView(model: model))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        // The keyboard's height: required-but-one, so the system's own constraints win while it
        // animates in, and the view sizes itself rather than taking the system keyboard's height.
        (view as? UIInputView)?.allowsSelfSizing = true
        let height = view.heightAnchor.constraint(equalToConstant: 216)
        height.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            height,
        ])
        host.didMove(toParent: self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model.appeared()
    }

    /// The system's own globe comes and goes (docked or floating on an iPad, an iPhone app on an
    /// iPad): whether the keyboard shows one is asked again on every layout, as Apple recommends.
    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        model.laidOut(width: view.bounds.width, needsGlobe: needsInputModeSwitchKey)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model.disappeared()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        model.fieldChanged()
        model.checkMessageSent()
    }

    /// Opens the app. A keyboard has no `UIApplication.shared`; the app object is reached through
    /// the responder chain, as every keyboard that opens its app does.
    func openApp(_ url: URL) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication, application.responds(to: selector) {
                typealias Open = @convention(c) (NSObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                let open = unsafeBitCast(application.method(for: selector), to: Open.self)
                open(application, selector, url as NSURL, NSDictionary(), nil)
                log.notice("opened the app")
                return
            }
            responder = current.next
        }
        log.error("couldn't open the app: no application in the responder chain")
    }
}

/// The keyboard's state: the app's last status, and typing its takes into the field.
@MainActor
@Observable
final class KeyboardModel {
    private(set) var status: DictationKeyboard.Status?
    private(set) var hasFullAccess = false
    /// No system globe below the keyboard (Home-button iPhones, some iPads): the keyboard shows one.
    private(set) var needsGlobe = false
    /// The field's return key, as the app asked for it.
    private(set) var returnTitle = String(localized: "return")
    /// Waiting for the app to answer a command (or to come up after being opened).
    private(set) var waiting = false
    /// Which button was tapped last, the one that shows the wait.
    private(set) var tapped: DictationKeyboard.TakeKind?
    /// The space bar is held: the keyboard is a trackpad for the cursor.
    private(set) var trackpad = false
    /// The keyboard's width, for its layout (the iPad's floating keyboard is narrow).
    private(set) var width: CGFloat = 375

    /// Weak: the SwiftUI view keeps the model, and a status notification can still arrive after
    /// the system let go of the keyboard; there's no field to type in then.
    @ObservationIgnored private weak var controller: KeyboardViewController?
    @ObservationIgnored private var channel: DictationKeyboard.Channel?
    @ObservationIgnored private var observer: DictationKeyboard.Observer?
    @ObservationIgnored private var typing = KeyboardTyping()
    @ObservationIgnored private var fallback: Task<Void, Never>?
    /// The microphone tap that went to Happier: the take starts by itself once back.
    @ObservationIgnored private var autoStart = KeyboardAutoStart()
    private static let typingKey = "keyboard.typing"
    private static let autoStartKey = "keyboard.autoStart"

    init(controller: KeyboardViewController) {
        self.controller = controller
    }

    var listening: Bool { status?.isListening() ?? false }
    /// The take under way says what message to write.
    var listeningToMessage: Bool { listening && status?.kind == .message }
    /// The message is being written, from the moment its last words are.
    var writing: Bool { status?.isWriting() == true || (listeningToMessage && status?.phase == .finishing) }
    var microphoneOn: Bool { status?.microphoneOn() ?? false }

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
        observer = DictationKeyboard.observe(DictationKeyboard.statusNotification) { [weak self] in
            self?.statusChanged()
        }
        statusChanged()
        restartLeftTake()
    }

    /// Back with the app still recording a take this keyboard left (it closed mid-take and the
    /// finish didn't arrive): the button would show red and type nothing. That take ends and a new
    /// one starts, typing here.
    private func restartLeftTake() {
        guard let status, status.isListening(), typing.hasLeft(take: status.take) else { return }
        log.notice("back with a left take still recording: finishing it and starting a new one")
        autoStart.opened(for: status.kind, waitingOut: status.take)
        saveAutoStart()
        send(status.kind == .message ? .cancel : .finish)
    }

    /// The keyboard went away (another field's keyboard, the app closed, the message sent): a take
    /// still listening ends, so it doesn't record on with no field to type into.
    func disappeared() {
        if listening || writing, let take = status?.take {
            log.notice("keyboard closed mid-take: ending it")
            // A message has typed nothing yet: there's no field left to write it for.
            send(status?.kind == .message ? .cancel : .finish)
            typing.leave(take: take)
            saveTyping()
        }
        observer = nil
        fallback?.cancel()
        waiting = false
    }

    func fieldChanged() {
        guard let proxy else { return }
        let title: String = switch proxy.returnKeyType {
        case .go: String(localized: "go")
        case .search, .google, .yahoo: String(localized: "search")
        case .send: String(localized: "send")
        case .done: String(localized: "done")
        case .next: String(localized: "next")
        case .join: String(localized: "join")
        default: String(localized: "return")
        }
        if title != returnTitle { returnTitle = title }
    }

    // MARK: Keys

    func micTapped() { takeTapped(nil) }

    /// Starts a take whose words say what to write; tapped again, the message is written.
    func messageTapped() { takeTapped(.message) }

    private func takeTapped(_ kind: DictationKeyboard.TakeKind?) {
        guard hasFullAccess, let channel else {
            log.notice("mic tapped without Full Access")
            return
        }
        tapped = kind
        let current = channel.readStatus()
        log.notice("mic tapped: app \(current.map { "\($0.phase.rawValue) on=\($0.microphoneOn())" } ?? "silent", privacy: .public)")
        if current?.isListening() == true {
            autoStart.cancel()
            saveAutoStart()
            send(.finish)
        } else if current?.microphoneOn() == true {
            start(kind)
            // No answer (the app was killed since its last heartbeat): open it instead.
            let sent = current?.take
            fallback?.cancel()
            fallback = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard let self, !Task.isCancelled, self.status?.take == sent, !self.listening else { return }
                self.open(for: kind)
            }
        } else {
            open(for: kind)
        }
    }

    private func start(_ kind: DictationKeyboard.TakeKind?) { send(kind == .message ? .startMessage : .start) }

    func turnMicrophoneOff() {
        send(.endStandby)
    }

    func space() { proxy?.insertText(" ") }
    func newline() {
        proxy?.insertText("\n")
        // A send key: the app takes the text and empties the field a moment later.
        guard proxy?.returnKeyType == .send else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            self?.checkMessageSent()
        }
    }

    /// The field emptied under the take's words: the message went out. The take ends there and the
    /// app starts a new one, so what's said next is typed from scratch, never the sent words again.
    func checkMessageSent() {
        guard let proxy, !proxy.hasText, let status, status.isListening(),
              typing.messageSent(take: status.take) else { return }
        log.notice("message sent mid-take: starting a new take")
        saveTyping()
        send(.next)
    }
    func deleteBackward() {
        stopForEditing()
        proxy?.deleteBackward()
    }

    /// Deleting or moving the cursor mid-take: you're fixing the text, so the take stops and types
    /// nothing more (it would keep writing over what you're fixing).
    private func stopForEditing() {
        // A message being said has typed nothing: fixing the field meanwhile gets in no one's way.
        guard listening, !listeningToMessage, let take = status?.take else { return }
        log.notice("edited while listening: finishing the take")
        send(.finish)
        typing.leave(take: take)
        saveTyping()
    }

    var globeTarget: UIInputViewController? { controller }

    private var proxy: (any UITextDocumentProxy)? { controller?.textDocumentProxy }

    // MARK: Trackpad

    @ObservationIgnored private lazy var tick = UISelectionFeedbackGenerator()

    func trackpadBegan() {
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

    // MARK: The app

    private func open(for kind: DictationKeyboard.TakeKind?) {
        autoStart.opened(for: kind)
        saveAutoStart()
        waiting = true
        controller?.openApp(DictationKeyboard.openURL)
    }

    private func send(_ action: DictationKeyboard.Command.Action) {
        waiting = [.start, .startMessage, .finish, .next].contains(action)
        channel?.send(DictationKeyboard.Command(action: action))
    }

    private func statusChanged() {
        guard let status = channel?.readStatus() else { return }
        if status != self.status { self.status = status }
        if status.isListening() || status.final || status.phase == .off { waiting = false }
        typeTake(status)
        // Back from Happier, which turned the microphone on for the tap that opened it.
        let hadRequest = autoStart.requested != nil
        if autoStart.shouldStart(microphoneOn: status.microphoneOn(), listening: status.isListening(), take: status.take) {
            log.notice("back from Happier with the microphone on: starting the take")
            tapped = autoStart.kind
            start(autoStart.kind)
        }
        if hadRequest { saveAutoStart() }
    }

    private func typeTake(_ status: DictationKeyboard.Status) {
        guard let proxy else { return }
        checkMessageSent()
        let tookOver = typing.userTookOver
        let edit = typing.edit(for: status, before: proxy.documentContextBeforeInput,
                               returnTypesALine: (proxy.returnKeyType ?? .default) == .default)
        if typing.userTookOver != tookOver {
            // The user tapped into the text and edited it: the take stops, so it neither types into
            // their fix nor hears on for a field it no longer writes to.
            log.notice("field edited while listening: finishing the take")
            saveTyping()
            if listening { send(.finish) }
            return
        }
        guard let edit else { return }
        if !edit.isEmpty {
            for _ in 0..<edit.delete { proxy.deleteBackward() }
            if !edit.insert.isEmpty { proxy.insertText(edit.insert) }
        }
        saveTyping()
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

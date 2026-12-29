import Foundation
import HappierKit
import HappierScreenKit
import LocalAuthentication
import Observation
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// This device's preferences for viewing a Mac (Settings → Remote Screen).
enum RemoteScreenPreferences {
    static let requireUnlockKey = "happier.remoteScreen.requireUnlock"
    static let inputModeKey = "happier.remoteScreen.inputMode"
    static let clientIdKey = "happier.remoteScreen.clientId"

    /// Face ID (or the passcode) before a Mac's screen opens: on by default on iPhone and iPad,
    /// which leave the house; off on a Mac.
    static var requireUnlockDefault: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    static var requireUnlock: Bool {
        UserDefaults.standard.object(forKey: requireUnlockKey) as? Bool ?? requireUnlockDefault
    }

    @MainActor
    static var idiom: RemoteScreenIdiom {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone ? .phone : .pad
        #else
        .mac
        #endif
    }

    @MainActor
    static var inputMode: RemoteScreenInputMode {
        UserDefaults.standard.string(forKey: inputModeKey).flatMap(RemoteScreenInputMode.init(rawValue:)) ?? .default(for: idiom)
    }

    /// Stable per install, so the Mac's log tells devices apart.
    static var clientId: String {
        if let id = UserDefaults.standard.string(forKey: clientIdKey) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: clientIdKey)
        return id
    }

    @MainActor
    static var clientName: String {
        #if os(iOS)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? "Mac"
        #endif
    }
}

/// One look at a Mac's screen (planes/pantalla-remota.md): unlock, ask the Mac's helper over the
/// relay, then picture and input over the direct WebRTC link. Owns the zoom, the gesture
/// interpretation and the toolbar's modifiers.
@MainActor
@Observable
final class RemoteScreenModel {
    enum Phase: Equatable {
        case idle
        case unlocking
        case connecting
        case connected
        case interrupted
        case ended(Ending)
    }

    enum Ending: Equatable {
        case closed
        /// Nobody used it for a while (`RemoteScreenStay`): coming back to it connects again.
        case rested
        case displaced
        /// The devices never reached each other. `relay`: the Mac offered a TURN relay, so being
        /// on different networks wasn't the reason.
        case unreachable(relay: Bool)
        case lost
        /// The Mac doesn't serve the remote screen: Happier Screen is off or not installed there.
        case notServed
        case screenPermissionMissing
        case refused(String)
        case locked
        case failed(String)
    }

    let machineId: String
    private(set) var machineName: String
    let idiom: RemoteScreenIdiom
    private(set) var phase: Phase = .idle
    private(set) var display: RemoteScreenDisplay?
    private(set) var canControl = false
    private(set) var missing: [RemoteScreenPermission] = []
    private(set) var roundTripMs: Double?
    /// Whether the Mac offered a TURN relay for this session (`Ending.unreachable`).
    private var relayOffered = false
    /// A short message over the picture ("Copied from the Mac").
    private(set) var toast: String?
    private(set) var geometry = RemoteScreenGeometry(screenSize: CGSize(width: 16, height: 10), viewSize: CGSize(width: 16, height: 10))
    private(set) var sticky = RemoteScreenStickyModifiers()
    var mode: RemoteScreenInputMode {
        didSet {
            interpreter.mode = mode
            UserDefaults.standard.set(mode.rawValue, forKey: RemoteScreenPreferences.inputModeKey)
        }
    }
    /// The touch keyboard is up.
    var keyboardShown = false

    private var interpreter: RemoteScreenGestureInterpreter
    private var session: ScreenViewerSession?
    /// Changes with each connection and when it's closed here.
    private var attempt = 0
    private var renderer: ScreenVideoRenderer?
    private var buttonModifiers: [RemoteScreenMouseButton: RemoteScreenModifiers] = [:]
    private var toastTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var store: HappierStore?
    private var viewScale: CGFloat = 2

    init(machineId: String, machineName: String) {
        self.machineId = machineId
        self.machineName = machineName
        idiom = RemoteScreenPreferences.idiom
        let mode = RemoteScreenPreferences.inputMode
        self.mode = mode
        interpreter = RemoteScreenGestureInterpreter(mode: mode)
    }

    var isActive: Bool {
        switch phase {
        case .unlocking, .connecting, .connected, .interrupted: true
        case .idle, .ended: false
        }
    }

    /// Where this device draws its own marker for the Mac's pointer, in the canvas's points. In
    /// trackpad mode the finger isn't on the pointer, and on a phone the pointer in the picture is a
    /// couple of points tall (a 3440-point-wide display in 390): without a marker nothing shows where
    /// it is. It marks where the pointer was last sent, so it moves ahead of the picture.
    var pointerMarker: CGPoint? {
        guard mode == .trackpad, canControl, phase == .connected || phase == .interrupted else { return nil }
        return geometry.viewPoint(interpreter.cursor)
    }

    // MARK: - Session

    /// Unlocks if asked to (`mustUnlock`, the setting allowing it), then connects. Safe to call again after
    /// an ending (Try Again). `unlocked` is called once this device's owner is known to be here.
    func start(store: HappierStore, mustUnlock: Bool = true, unlocked: () -> Void = {}) async {
        guard !isActive else { return }
        self.store = store
        phase = .unlocking
        // Opened from a conversation before Machines loaded: read them for the Mac's name.
        if !store.machines.contains(where: { $0.id == machineId }) { await store.refreshMachines() }
        if let name = store.machines.first(where: { $0.id == machineId })?.name { machineName = name }
        guard phase == .unlocking else { return }
        if mustUnlock, RemoteScreenPreferences.requireUnlock {
            let allowed = await Self.unlock(reason: String(localized: "See and control \(machineName)"))
            // Closed meanwhile.
            guard phase == .unlocking else { return }
            guard allowed else {
                phase = .ended(.locked)
                return
            }
        }
        unlocked()
        phase = .connecting
        // Back in the app, the relay takes a moment to be there.
        for _ in 0..<40 where store.connection != .online { try? await Task.sleep(for: .milliseconds(250)) }
        guard phase == .connecting else { return }
        session?.close()
        attempt += 1
        let machineId = machineId, attempt = attempt
        let viewer = ScreenViewerSession(clientName: RemoteScreenPreferences.clientName, events: .init(
            state: { [weak self] state in Self.onMain { self?.sessionChanged(state, attempt: attempt) } },
            message: { [weak self] message in Self.onMain { self?.received(message) } },
            videoSize: { [weak self] size in Self.onMain { self?.videoSizeChanged(size) } }))
        session = viewer
        if let renderer { viewer.attach(renderer) }
        let view = geometry.viewSize
        let scale = Double(viewScale)
        do {
            // The relay's STUN and TURN come from the Mac (it signs the TURN username). A Mac with
            // none set up answers with an empty list and is reached on one network or Tailscale.
            let status = try await store.machineRPC(machineId, method: RemoteScreenRPC.name(.status), params: [:], timeout: .seconds(20))
            let iceServers = try RemoteScreenRPC.decodeResult(RemoteScreenStatus.self, from: status).iceServers
            relayOffered = iceServers.contains(where: \.isRelay)
            let response = try await viewer.connect(
                clientId: RemoteScreenPreferences.clientId, idiom: idiom,
                viewport: RemoteScreenViewport(w: view.width, h: view.height, scale: scale), iceServers: iceServers) { request in
                    let result = try await store.machineRPC(machineId, method: RemoteScreenRPC.name(.connect),
                                                            params: try JSONValue.from(request), timeout: .seconds(20))
                    return try RemoteScreenRPC.decodeResult(RemoteScreenConnectResponse.self, from: result)
                }
            guard attempt == self.attempt else { return }
            show(response.display)
            canControl = response.canControl
            missing = response.missing
            startStats()
        } catch _ where attempt != self.attempt {
            return
        } catch let error as HappierStore.RPCError where RemoteScreenRPC.notServedCodes.contains(error.code ?? "") {
            phase = .ended(.notServed)
        } catch let error as RemoteScreenError {
            phase = .ended(error.code == .screenPermissionMissing ? .screenPermissionMissing : .refused(error.message))
        } catch {
            if case .ended = phase {} else { phase = .ended(.failed(error.localizedDescription)) }
        }
    }

    /// Ends the session and tells the Mac (best effort: the link closing tells it too).
    func close(_ ending: Ending = .closed) {
        statsTask?.cancel()
        keyboardShown = false
        attempt += 1
        if case .ended = phase {} else { phase = .ended(ending) }
        guard let session else { return }
        self.session = nil
        let sessionId = session.sessionId
        session.close()
        guard let sessionId, let store else { return }
        let machineId = machineId
        Task {
            guard let params = try? JSONValue.from(RemoteScreenDisconnectRequest(sessionId: sessionId)) else { return }
            _ = try? await store.machineRPC(machineId, method: RemoteScreenRPC.name(.disconnect), params: params, timeout: .seconds(5))
        }
    }

    /// The view that draws the picture; the last one to ask, when one takes over from another.
    func attach(_ renderer: ScreenVideoRenderer) {
        self.renderer = renderer
        session?.attach(renderer)
    }

    func detach(_ renderer: ScreenVideoRenderer) {
        if self.renderer === renderer { self.renderer = nil }
        session?.detach(renderer)
    }

    func setViewSize(_ size: CGSize, scale: CGFloat) {
        viewScale = scale
        guard size.width > 0, size.height > 0, size != geometry.viewSize else { return }
        geometry.viewSize = size
        // The keyboard came up: what is being typed in, where the pointer last was, is in sight.
        if keyboardShown, geometry.isZoomed { geometry.reveal(interpreter.cursor, margin: 60) }
    }

    // MARK: - Pointer

    func handle(_ gesture: RemoteScreenGesture) {
        let actions = interpreter.handle(gesture, geometry: &geometry)
        guard canControl else { return }
        for action in actions { perform(action) }
    }

    /// From a Mac's own mouse (no interpretation: it points where it points).
    func pointer(at viewPoint: CGPoint) {
        guard canControl else { return }
        let point = geometry.normalized(viewPoint)
        if geometry.isZoomed { geometry.reveal(point) }
        session?.send(RemoteScreenPointerMessage.move(point))
    }

    func button(_ button: RemoteScreenMouseButton, down: Bool, at viewPoint: CGPoint, clicks: Int, modifiers: RemoteScreenModifiers) {
        guard canControl else { return }
        session?.send(.button(button, down: down, at: geometry.normalized(viewPoint), clicks: clicks, modifiers: modifiers))
    }

    func scroll(dx: Double, dy: Double, at viewPoint: CGPoint) {
        guard canControl else { return }
        let distance = geometry.screenDelta(CGSize(width: dx, height: dy))
        session?.send(RemoteScreenPointerMessage.scroll(dx: distance.width, dy: distance.height, at: geometry.normalized(viewPoint)))
    }

    func zoom(by factor: CGFloat, around viewPoint: CGPoint) {
        geometry.zoom(by: factor, around: viewPoint)
    }

    func resetZoom() {
        geometry.resetZoom()
    }

    private func perform(_ action: RemoteScreenPointerAction) {
        switch action {
        case .move(let point):
            session?.send(RemoteScreenPointerMessage.move(point))
        case .scroll(let dx, let dy, let point, let inFocus):
            session?.send(RemoteScreenPointerMessage.scroll(dx: dx, dy: dy, at: point, inFocus: inFocus))
        case .button(let button, let down, let point, let clicks):
            // Toolbar modifiers apply to the click: taken on the press, kept for its release.
            let modifiers = down ? sticky.consume() : buttonModifiers[button] ?? []
            buttonModifiers[button] = down ? modifiers : nil
            session?.send(.button(button, down: down, at: point, clicks: clicks, modifiers: modifiers))
        }
    }

    // MARK: - Keyboard

    /// A hardware key (iPad keyboard, the Mac's own), already as a Mac key code.
    func key(_ code: UInt16, down: Bool, modifiers: RemoteScreenModifiers) {
        guard canControl else { return }
        var all = modifiers
        if down, RemoteScreenKeymap.modifier(forKeyCode: code) == nil { all.formUnion(sticky.consume()) }
        session?.send(.key(code: code, down: down, modifiers: all))
    }

    /// Text from the touch keyboard or dictation. With toolbar modifiers held, a letter or digit
    /// goes as its key (⌘ then "c" copies).
    func type(_ text: String) {
        guard canControl else { return }
        if !sticky.active.isEmpty, text.count == 1, let character = text.first, let code = RemoteScreenKeymap.keyCode(forCharacter: character) {
            press(code)
            return
        }
        for piece in RemoteScreenKeymap.typing(text) {
            switch piece {
            case .text(let run): session?.send(.text(run))
            case .key(let code): press(code)
            }
        }
    }

    /// A key pressed and released, with the toolbar's modifiers (Esc, Tab, arrows, ⌫).
    func press(_ code: UInt16) {
        guard canControl else { return }
        let modifiers = sticky.consume()
        session?.send(.key(code: code, down: true, modifiers: modifiers))
        session?.send(.key(code: code, down: false, modifiers: modifiers))
    }

    func tapModifier(_ modifier: RemoteScreenModifiers) {
        sticky.tap(modifier)
    }

    /// The sizes the Mac can take while this device watches; nil when there's nothing to choose.
    var sizeMenu: RemoteScreenSizeMenu? {
        guard let display, let sizes = display.sizes else { return nil }
        let menu = RemoteScreenSizeMenu(sizes: sizes, original: display.original ?? RemoteScreenSize(display), viewport: geometry.viewSize)
        return menu.suggested == nil && menu.others.isEmpty ? nil : menu
    }

    /// nil: the Mac's own size again.
    func resize(_ size: RemoteScreenSize?) {
        guard canControl else { return }
        resetZoom()
        session?.send(.resolution(size))
    }

    func shortcut(_ shortcut: RemoteScreenKeymap.Shortcut) {
        guard canControl else { return }
        for message in shortcut.messages { session?.send(message) }
    }

    /// This device's clipboard onto the Mac's, then ⌘V there.
    func paste(_ text: String) {
        guard canControl, !text.isEmpty else { return }
        guard text.utf8.count <= RemoteScreenControlMessage.maxClipboard else {
            showToast(String(localized: "Too much text to paste at once."))
            return
        }
        session?.send(.clipboard(text))
        shortcut(.paste)
    }

    // MARK: - Events

    nonisolated private static func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated(work) }
    }

    private func sessionChanged(_ state: ScreenViewerSession.State, attempt: Int) {
        // One that was replaced or closed has nothing more to say.
        guard attempt == self.attempt else { return }
        switch state {
        case .connecting: if phase != .connecting { phase = .connecting }
        case .connected: phase = .connected
        case .interrupted: phase = .interrupted
        case .ended(let ending):
            statsTask?.cancel()
            switch ending {
            case .closed: phase = .ended(.closed)
            case .displaced: phase = .ended(.displaced)
            case .unreachable: phase = .ended(.unreachable(relay: relayOffered))
            case .lost: phase = .ended(.lost)
            case .refused(let message):
                // `start` reads the refusal itself, with its code.
                if case .ended = phase {} else if phase != .connecting { phase = .ended(.refused(message)) }
            }
        }
    }

    private func received(_ message: RemoteScreenControlMessage) {
        switch message {
        case .welcome(let display, let canControl, let missing):
            show(display)
            self.canControl = canControl
            self.missing = missing
        case .display(let display):
            show(display)
        case .clipboard(let text):
            Self.copyLocally(text)
            showToast(String(localized: "Copied from \(machineName)"))
        case .notice(_, let message):
            showToast(message)
        default:
            break
        }
    }

    private func show(_ display: RemoteScreenDisplay) {
        self.display = display
        if geometry.screenSize != display.size { geometry.screenSize = display.size }
    }

    private func videoSizeChanged(_ size: CGSize) {
        // The picture's shape is the display's; the size the display reports wins for mapping.
        guard display == nil, size.width > 0 else { return }
        geometry.screenSize = size
    }

    private func startStats() {
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                roundTripMs = session?.roundTripMs
            }
        }
    }

    private func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    private static func copyLocally(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    /// Face ID, Touch ID or the device passcode. A device with none of them set up opens directly.
    private static func unlock(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return true }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

#if os(macOS)
import CoreGraphics
import CoreVideo
import Foundation
import HappierKit

/// Where the Mac's picture comes from (ScreenCaptureKit in the helper, synthetic frames in tests).
public protocol ScreenFrameSource: AnyObject, Sendable {
    /// Starts sending `display`'s frames to `sink`. Throws when capture can't start.
    func start(display: RemoteScreenDisplay, into sink: ScreenFrameSink) async throws
    func stop() async
}

/// Where the viewer's input goes (CGEvent in the helper, a recorder in tests). Points are in the
/// Mac's global display coordinates (points, origin at the main display's top left).
public protocol ScreenInputSink: AnyObject, Sendable {
    func move(to point: CGPoint, dragging button: RemoteScreenMouseButton?)
    func button(_ button: RemoteScreenMouseButton, down: Bool, at point: CGPoint, clicks: Int, modifiers: RemoteScreenModifiers)
    /// `inFocus`: for the window in use, even if the point is outside it.
    func scroll(dx: Double, dy: Double, at point: CGPoint, inFocus: Bool)
    func key(_ code: UInt16, down: Bool, modifiers: RemoteScreenModifiers)
    func type(_ text: String)
    func setClipboard(_ text: String)
}

/// The Mac's side of the remote screen (plan §3–5): answers `device.screen.v1.*`, keeps one viewer
/// at a time (a new one displaces the old), streams the screen to it and applies its input. The
/// helper supplies capture, input, permissions and the relay; this owns the session rules.
public final class ScreenHostService: @unchecked Sendable {
    public struct Viewer: Equatable, Sendable {
        public var sessionId: String
        public var clientName: String
        public var idiom: RemoteScreenIdiom
    }

    public struct Environment: Sendable {
        public var hostVersion: String
        /// Displays and permissions, read fresh for each request.
        public var status: @Sendable () -> (displays: [RemoteScreenDisplay], permissions: RemoteScreenPermissions)
        /// A display's bounds in global coordinates, to place the viewer's clicks.
        public var bounds: @Sendable (UInt32) -> CGRect?
        public var makeSource: @Sendable () -> any ScreenFrameSource
        public var input: any ScreenInputSink
        /// Turns the Mac's displays on for someone arriving: asleep, macOS doesn't list them.
        public var wake: @Sendable (_ clientName: String) -> Void
        /// How long a display may take to come on after that.
        public var wakeTimeout: Duration
        /// Gives a display another of its sizes, or its own back (nil); false when it doesn't take it.
        public var resize: @Sendable (UInt32, RemoteScreenSize?) -> Bool
        /// The relay's STUN and TURN, with a TURN username signed now (none: one network or
        /// Tailscale). The Mac uses them and hands them to the viewer with its status.
        public var iceServers: @Sendable () -> [RemoteScreenIceServer]
        /// Someone started or stopped watching (menu-bar indicator, keeping the display awake).
        public var viewerChanged: @Sendable (Viewer?) -> Void
        /// A connect found Screen Recording missing: the helper restarts so a grant takes effect.
        public var screenPermissionMissing: @Sendable () -> Void
        public var log: @Sendable (String) -> Void
        public var now: @Sendable () -> Date

        public init(hostVersion: String,
                    status: @escaping @Sendable () -> (displays: [RemoteScreenDisplay], permissions: RemoteScreenPermissions),
                    bounds: @escaping @Sendable (UInt32) -> CGRect?, makeSource: @escaping @Sendable () -> any ScreenFrameSource,
                    input: any ScreenInputSink, wake: @escaping @Sendable (String) -> Void = { _ in }, wakeTimeout: Duration = .seconds(8),
                    resize: @escaping @Sendable (UInt32, RemoteScreenSize?) -> Bool = { _, _ in false },
                    iceServers: @escaping @Sendable () -> [RemoteScreenIceServer] = { [] },
                    viewerChanged: @escaping @Sendable (Viewer?) -> Void = { _ in },
                    screenPermissionMissing: @escaping @Sendable () -> Void = {}, log: @escaping @Sendable (String) -> Void = { _ in },
                    now: @escaping @Sendable () -> Date = { Date() }) {
            self.hostVersion = hostVersion
            self.status = status
            self.bounds = bounds
            self.makeSource = makeSource
            self.input = input
            self.wake = wake
            self.wakeTimeout = wakeTimeout
            self.resize = resize
            self.iceServers = iceServers
            self.viewerChanged = viewerChanged
            self.screenPermissionMissing = screenPermissionMissing
            self.log = log
            self.now = now
        }
    }

    /// The video sent: enough for text on an ultrawide at 30–60 fps on a LAN (Phase 0 measured
    /// 3440×1440 at ~6–12 Mbps while things move).
    public static let defaultMaxKbps = 20_000
    public static let defaultFramerate = 60
    /// Time for the viewer's link to open after the answer; past it the session is dropped.
    public static let linkTimeout: Duration = .seconds(20)

    /// The kinds of addresses a description carries, for the log: `host+srflx+relay`. A viewer
    /// outside this Mac's network with `host` alone can't get here.
    private static func candidates(in sdp: String) -> String {
        let kinds = ScreenCandidateKind.kinds(in: sdp).map(\.rawValue)
        return kinds.isEmpty ? "none" : kinds.joined(separator: "+")
    }

    private final class Session: @unchecked Sendable {
        let viewer: Viewer
        let peer: ScreenPeer
        let sink: ScreenFrameSink
        var source: any ScreenFrameSource
        var display: RemoteScreenDisplay
        /// The one being shown or about to be, while its capture starts.
        var showing: RemoteScreenDisplay
        /// macOS stopped listing it.
        var displayGone = false
        var bounds: CGRect
        var canControl: Bool
        var missing: [RemoteScreenPermission]
        var pressed = RemoteScreenPressedInputs()
        var linked = false
        /// The viewer gave the display another size: it gets its own back when they go.
        var resized = false
        /// For the log line when the session ends: whether a picture went out and input came in.
        let startedAt: Date
        var pointerMessages = 0
        var inputMessages = 0

        init(viewer: Viewer, peer: ScreenPeer, sink: ScreenFrameSink, source: any ScreenFrameSource, display: RemoteScreenDisplay,
             bounds: CGRect, canControl: Bool, missing: [RemoteScreenPermission], startedAt: Date) {
            self.viewer = viewer
            self.startedAt = startedAt
            self.peer = peer
            self.sink = sink
            self.source = source
            self.display = display
            showing = display
            self.bounds = bounds
            self.canControl = canControl
            self.missing = missing
        }
    }

    private let env: Environment
    private let lock = NSLock()
    /// Input and session changes run here, in arrival order (a key's up never overtakes its down).
    private let queue = DispatchQueue(label: "dev.happier.screen.host", qos: .userInteractive)
    private var replay = RemoteScreenReplayGuard()
    private var session: Session?

    public init(environment: Environment) {
        env = environment
    }

    public var viewer: Viewer? { lock.withLock { session?.viewer } }
    /// Frames handed to WebRTC in the current session.
    public var framesSent: Int { lock.withLock { session?.sink.framesPushed } ?? 0 }

    /// Answers one `device.screen.v1.*` call (params already opened); the result is to be sealed.
    public func handle(_ method: RemoteScreenRPC.Method, params: JSONValue) async -> JSONValue {
        do {
            switch method {
            case .status: return try RemoteScreenRPC.success(status())
            case .connect: return try RemoteScreenRPC.success(try await connect(params))
            case .disconnect:
                let request = try RemoteScreenRPC.decodeParams(RemoteScreenDisconnectRequest.self, from: params)
                await end(sessionId: request.sessionId, reason: "closed")
                return ["ok": true]
            }
        } catch let error as RemoteScreenError {
            env.log("\(method.rawValue) refused: \(error.code.rawValue) (\(error.message))")
            return RemoteScreenRPC.failure(error)
        } catch {
            env.log("\(method.rawValue) failed: \(error)")
            return RemoteScreenRPC.failure(RemoteScreenError(.unavailable, String(describing: error)))
        }
    }

    /// Ends the current session (the helper is quitting, or permissions changed).
    public func stop(reason: String) async {
        guard let id = viewer?.sessionId else { return }
        await end(sessionId: id, reason: reason)
    }

    /// Something from the Mac for the viewer (its clipboard).
    public func sendToViewer(_ message: RemoteScreenControlMessage) {
        queue.async { [weak self] in
            guard let self, let session = lock.withLock({ self.session }) else { return }
            reply(message, session)
        }
    }

    /// Accessibility applies to a running process: a grant mid-session gives the viewer control
    /// (and a revocation takes it away) without reconnecting.
    public func permissionsChanged(_ permissions: RemoteScreenPermissions) {
        queue.async { [weak self] in
            guard let self, let session = lock.withLock({ self.session }) else { return }
            let missing = permissions.missing
            guard session.canControl != permissions.accessibility || session.missing != missing else { return }
            session.canControl = permissions.accessibility
            session.missing = missing
            reply(.welcome(display: session.display, canControl: session.canControl, missing: missing), session)
        }
    }

    /// macOS added, removed or changed a display: the viewer keeps seeing the one they had, as it is now, or the
    /// main one when theirs is gone.
    public func displaysChanged() {
        // Read now, not in the queue: off and on again would look there as if nothing had happened.
        let displays = env.status().displays
        queue.async { [weak self] in
            guard let self, let session = lock.withLock({ self.session }) else { return }
            guard let same = displays.first(where: { $0.id == session.showing.id }) else {
                // Its capture ended with it, even if it comes back just as it was.
                session.displayGone = true
                if let other = displays.first(where: \.main) ?? displays.first { show(other.id, session) }
                return
            }
            guard session.displayGone || same.size != session.showing.size || same.scale != session.showing.scale else { return }
            show(same.id, session)
        }
    }

    // MARK: - Requests

    private func status() -> RemoteScreenStatus {
        let current = env.status()
        return RemoteScreenStatus(hostVersion: env.hostVersion, displays: current.displays, permissions: current.permissions,
                                  busy: viewer.map { .init(clientName: $0.clientName) }, features: ["control", "clipboard"],
                                  iceServers: env.iceServers())
    }

    private func connect(_ params: JSONValue) async throws -> RemoteScreenConnectResponse {
        let request = try RemoteScreenRPC.decodeParams(RemoteScreenConnectRequest.self, from: params)
        let now = env.now()
        let refusal = lock.withLock { () -> RemoteScreenError? in
            do { try replay.admit(nonce: request.nonce, ts: request.ts, now: now) } catch {
                return error as? RemoteScreenError ?? RemoteScreenError(.invalidRequest, "\(error)")
            }
            return nil
        }
        if let refusal { throw refusal }
        guard env.status().permissions.screen else {
            env.screenPermissionMissing()
            throw RemoteScreenError(.screenPermissionMissing, "This Mac hasn't allowed Happier Screen to record the screen yet.")
        }

        // One viewer at a time: the newest wins. Before looking at the displays: the one leaving may have
        // changed theirs, and leaves them as they were.
        if let previous = viewer {
            env.log("\(request.clientName) displaces \(previous.clientName)")
            await end(sessionId: previous.sessionId, reason: "displaced")
        }
        let current = await wakeDisplays(for: request.clientName)
        guard let display = current.displays.first(where: \.main) ?? current.displays.first,
              let bounds = env.bounds(display.id) else {
            throw RemoteScreenError(.noDisplay, "This Mac has no display to share.")
        }

        let viewer = Viewer(sessionId: UUID().uuidString, clientName: request.clientName, idiom: request.idiom)
        let id = viewer.sessionId
        let peer = try ScreenPeer(iceServers: env.iceServers(), handlers: .init(
            control: { [weak self] data in
                guard let self else { return }
                queue.async { self.control(data, session: id) }
            },
            pointer: { [weak self] data in
                guard let self else { return }
                queue.async { self.pointer(data, session: id) }
            },
            state: { [weak self] state in
                if state == .failed || state == .closed { self?.endLater(id, reason: "lost") }
            },
            channelsOpen: { [weak self] in
                guard let self else { return }
                queue.async { self.linked(id) }
            },
            channelClosed: { [weak self] in self?.endLater(id, reason: "lost") }))
        let sink = ScreenFrameSink()
        let answer: String
        do {
            answer = try await peer.answer(offer: request.offerSdp, sending: sink.track)
        } catch {
            peer.close()
            throw RemoteScreenError(.negotiationFailed, "The connection couldn't be set up: \(error)")
        }
        peer.limitVideo(maxKbps: Self.defaultMaxKbps, maxFramerate: Self.defaultFramerate)
        let source = env.makeSource()
        do {
            try await source.start(display: display, into: sink)
        } catch {
            peer.close()
            throw RemoteScreenError(.screenPermissionMissing, "Screen capture didn't start: \(error)")
        }
        let missing = current.permissions.missing
        let session = Session(viewer: viewer, peer: peer, sink: sink, source: source, display: display, bounds: bounds,
                              canControl: current.permissions.accessibility, missing: missing, startedAt: now)
        lock.withLock { self.session = session }
        env.log("\(viewer.clientName) (\(viewer.idiom.rawValue)) watching display \(display.id) \(Int(display.width))×\(Int(display.height)); "
            + "candidates: viewer \(Self.candidates(in: request.offerSdp)), this Mac \(Self.candidates(in: answer))")
        env.viewerChanged(viewer)
        Task { [weak self] in
            try? await Task.sleep(for: Self.linkTimeout)
            guard let self, self.lock.withLock({ self.session.map { $0.viewer.sessionId == id && !$0.linked } ?? false }) else { return }
            self.env.log("\(viewer.clientName) never reached this Mac directly; ending the session")
            await self.end(sessionId: id, reason: "unreachable")
        }
        return RemoteScreenConnectResponse(sessionId: id, answerSdp: answer, display: display,
                                           canControl: current.permissions.accessibility, missing: missing)
    }

    /// The displays as they are, turned on first when the Mac lists none: asleep after a while without use, a
    /// monitor isn't there until something wakes it.
    private func wakeDisplays(for clientName: String) async -> (displays: [RemoteScreenDisplay], permissions: RemoteScreenPermissions) {
        var current = env.status()
        guard current.displays.isEmpty else { return current }
        env.log("no display is on; waking them for \(clientName)")
        env.wake(clientName)
        let deadline = ContinuousClock.now + env.wakeTimeout
        while current.displays.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            current = env.status()
        }
        return current
    }

    // MARK: - Session

    private func current(_ id: String) -> Session? {
        lock.withLock { session?.viewer.sessionId == id ? session : nil }
    }

    private func endLater(_ id: String, reason: String) {
        Task { [weak self] in await self?.end(sessionId: id, reason: reason) }
    }

    private func end(sessionId id: String, reason: String) async {
        let ended = lock.withLock { () -> Session? in
            guard let session, session.viewer.sessionId == id else { return nil }
            self.session = nil
            return session
        }
        guard let ended else { return }
        // Nothing stays pressed on the Mac after a viewer leaves, however it left.
        let (source, pointerMessages, inputMessages) = await withCheckedContinuation { (done: CheckedContinuation<(any ScreenFrameSource, Int, Int), Never>) in
            queue.async { [env] in
                let held = ended.pressed.releaseAll()
                for code in held.keys { env.input.key(code, down: false, modifiers: []) }
                for button in held.buttons {
                    env.input.button(button, down: false, at: CGPoint(x: ended.bounds.midX, y: ended.bounds.midY), clicks: 1, modifiers: [])
                }
                if !held.keys.isEmpty || !held.buttons.isEmpty {
                    env.log("released \(held.keys.count) keys and \(held.buttons.count) buttons left held")
                }
                done.resume(returning: (ended.source, ended.pointerMessages, ended.inputMessages))
            }
        }
        if reason != "lost" { ended.peer.send(RemoteScreenControlMessage.bye(reason: reason).encoded(), on: RemoteScreenChannel.control) }
        await source.stop()
        if ended.resized, !env.resize(ended.display.id, nil) { env.log("display \(ended.display.id) didn't take its own size back") }
        ended.peer.close()
        let seconds = Int(env.now().timeIntervalSince(ended.startedAt).rounded())
        env.log("\(ended.viewer.clientName) stopped watching (\(reason)) after \(seconds) s: \(ended.sink.framesPushed) frames sent, \(pointerMessages) pointer and \(inputMessages) key or click messages received")
        if viewer == nil { env.viewerChanged(nil) }
    }

    private func linked(_ id: String) {
        guard let session = current(id) else { return }
        lock.withLock { session.linked = true }
    }

    private func reply(_ message: RemoteScreenControlMessage, _ session: Session) {
        session.peer.send(message.encoded(), on: RemoteScreenChannel.control)
    }

    /// On `queue`.
    private func control(_ data: Data, session id: String) {
        guard let session = current(id) else { return }
        let message: RemoteScreenControlMessage
        do { message = try RemoteScreenControlMessage(data: data) } catch {
            reply(.notice(code: error.code.rawValue, message: error.message), session)
            return
        }
        switch message {
        case .hello:
            lock.withLock { session.linked = true }
            reply(.welcome(display: session.display, canControl: session.canControl, missing: session.missing), session)
        case .ping(let ts):
            reply(.pong(ts), session)
        case .quality(let fps, let maxKbps):
            session.peer.limitVideo(maxKbps: maxKbps, maxFramerate: fps)
        case .selectDisplay(let displayId):
            guard displayId != session.display.id else { return }
            if session.resized { session.resized = !env.resize(session.display.id, nil) }
            show(displayId, session)
        case .resolution(let size) where session.canControl:
            guard size != nil || session.resized else { return }
            guard env.resize(session.display.id, size) else {
                reply(.notice(code: "resolution_failed", message: "This Mac's display didn't take that size."), session)
                return
            }
            session.resized = size != nil
            env.log("display \(session.display.id) " + (size.map { "set to \($0.width)×\($0.height) for \(session.viewer.clientName)" } ?? "back to its own size"))
            show(session.display.id, session)
        case .resolution, .key, .text, .button, .clipboard:
            session.inputMessages += 1
            guard session.canControl else {
                reply(.notice(code: "control_unavailable", message: "This Mac hasn't allowed Happier Screen to control it (Accessibility)."), session)
                return
            }
            apply(message, session)
        case .welcome, .display, .pong, .notice, .bye:
            break
        }
    }

    private func apply(_ message: RemoteScreenControlMessage, _ session: Session) {
        let input = env.input
        switch message {
        case .key(let code, let down, let modifiers):
            // A down for a key already held is a repeat and goes through; an up for one never
            // pressed here doesn't.
            if session.pressed.key(code, down: down) || down { input.key(code, down: down, modifiers: modifiers) }
        case .text(let text):
            input.type(text)
        case .button(let button, let down, let point, let clicks, let modifiers):
            let at = RemoteScreenGeometry.displayPoint(point, in: session.bounds)
            if session.pressed.button(button, down: down) { input.button(button, down: down, at: at, clicks: clicks, modifiers: modifiers) }
        case .clipboard(let text):
            input.setClipboard(text)
        default:
            break
        }
    }

    /// On `queue`.
    private func pointer(_ data: Data, session id: String) {
        guard let session = current(id), let message = try? RemoteScreenPointerMessage(data: data) else { return }
        session.pointerMessages += 1
        guard session.canControl else { return }
        switch message {
        case .move(let point):
            env.input.move(to: RemoteScreenGeometry.displayPoint(point, in: session.bounds), dragging: session.pressed.heldButton)
        case .scroll(let dx, let dy, let point, let inFocus):
            env.input.scroll(dx: dx, dy: dy, at: RemoteScreenGeometry.displayPoint(point, in: session.bounds), inFocus: inFocus)
        }
    }

    /// Sends the viewer this display as it is now: another one, or the same at another size. On `queue`.
    private func show(_ displayId: UInt32, _ session: Session) {
        guard let display = env.status().displays.first(where: { $0.id == displayId }), let bounds = env.bounds(displayId) else {
            reply(.notice(code: "no_display", message: "That display isn't connected anymore."), session)
            return
        }
        session.showing = display
        session.displayGone = false
        let id = session.viewer.sessionId
        let old = session.source
        let next = env.makeSource()
        Task { [weak self] in
            await old.stop()
            do {
                try await next.start(display: display, into: session.sink)
            } catch {
                self?.env.log("showing display \(displayId) failed: \(error)")
                await self?.end(sessionId: id, reason: "lost")
                return
            }
            guard let self else { return }
            queue.async {
                guard let session = self.current(id) else {
                    Task { await next.stop() }
                    return
                }
                session.source = next
                session.display = display
                session.bounds = bounds
                self.reply(.display(display), session)
            }
        }
    }
}
#endif

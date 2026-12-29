import CoreGraphics
import Foundation
import HappierKit
@preconcurrency import WebRTC

/// The viewer's side of a remote-screen session (iPhone, iPad, Mac). The app supplies the relay
/// call (`device.screen.v1.connect` through `machineRPC`); after that the picture arrives and the
/// input leaves over the direct link.
public final class ScreenViewerSession: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case connecting
        case connected
        /// The direct link dropped; WebRTC may still bring it back.
        case interrupted
        case ended(Ending)
    }

    public enum Ending: Equatable, Sendable {
        case closed
        /// Another device started watching this Mac.
        case displaced
        /// The devices never reached each other directly (not on one network or Tailscale).
        case unreachable
        case lost
        case refused(String)
    }

    public struct Events: Sendable {
        public var state: @Sendable (State) -> Void
        /// The Mac's control messages (`welcome`, `display`, `clipboard`, `notice`).
        public var message: @Sendable (RemoteScreenControlMessage) -> Void
        /// The picture's size in pixels, when it starts and when it changes.
        public var videoSize: @Sendable (CGSize) -> Void

        public init(state: @escaping @Sendable (State) -> Void, message: @escaping @Sendable (RemoteScreenControlMessage) -> Void,
                    videoSize: @escaping @Sendable (CGSize) -> Void) {
            self.state = state
            self.message = message
            self.videoSize = videoSize
        }
    }

    public typealias Connect = @Sendable (RemoteScreenConnectRequest) async throws -> RemoteScreenConnectResponse

    /// Time for the devices to reach each other once the Mac answers (ICE over host candidates
    /// takes well under a second on one network, Phase 0).
    public static let linkTimeout: Duration = .seconds(15)
    /// A drop longer than this ends the session.
    public static let interruptionLimit: Duration = .seconds(10)
    static let pingInterval: Duration = .seconds(2)

    private let clientName: String
    private let events: Events
    private let lock = NSLock()
    private let relay: ScreenFrameRelay
    private let epoch = ContinuousClock.now
    private var peer: ScreenPeer?
    private var throttle = RemoteScreenPointerThrottle()
    private var flushScheduled = false
    private var linkOpen = false
    private var iceConnected = false
    private var current: State = .connecting
    private var sessionIdValue: String?
    private var roundTrip: Double?
    private var timers: [Task<Void, Never>] = []
    private var interruption: Task<Void, Never>?

    public init(clientName: String, events: Events) {
        self.clientName = clientName
        self.events = events
        relay = ScreenFrameRelay(onSize: events.videoSize)
    }

    public var state: State { lock.withLock { current } }
    public var sessionId: String? { lock.withLock { sessionIdValue } }
    /// Round trip to the Mac over the direct link, in milliseconds (control channel ping).
    public var roundTripMs: Double? { lock.withLock { roundTrip } }
    public var framesReceived: Int { relay.framesReceived }

    /// Where frames are drawn, starting with the last one.
    public func attach(_ renderer: ScreenVideoRenderer) { relay.attach(renderer) }
    public func detach(_ renderer: ScreenVideoRenderer) { relay.detach(renderer) }

    /// Offers over the relay and opens the direct link. Throws the Mac's refusal
    /// (`RemoteScreenError`) or a relay error; the session has then ended. `iceServers` come from
    /// the Mac's status (none: both devices must share a network or Tailscale); `relayOnly` sends
    /// everything through TURN, to check that path from the Mac's own network.
    @discardableResult
    public func connect(clientId: String, idiom: RemoteScreenIdiom, viewport: RemoteScreenViewport,
                        iceServers: [RemoteScreenIceServer] = [], relayOnly: Bool = false,
                        through connect: Connect) async throws -> RemoteScreenConnectResponse {
        let peer = try ScreenPeer(renderer: relay, iceServers: iceServers, relayOnly: relayOnly, handlers: .init(
            control: { [weak self] data in self?.received(data) },
            state: { [weak self] state in self?.peerChanged(state) },
            channelsOpen: { [weak self] in self?.channelsOpened() },
            channelClosed: { [weak self] in self?.finish(.lost) }))
        lock.withLock { self.peer = peer }
        do {
            let offer = try await peer.makeOffer()
            let response = try await connect(RemoteScreenConnectRequest(
                clientId: clientId, clientName: clientName, idiom: idiom, viewport: viewport, offerSdp: offer))
            try Task.checkCancellation()
            lock.withLock { sessionIdValue = response.sessionId }
            try await peer.accept(answer: response.answerSdp)
            startTimers()
            return response
        } catch {
            if let refusal = error as? RemoteScreenError { finish(.refused(refusal.message)) } else { finish(.refused(String(describing: error))) }
            throw error
        }
    }

    public func send(_ message: RemoteScreenControlMessage) {
        // The pointer gets where a click or key lands before it does.
        switch message {
        case .button, .key, .text: flushPointer(all: true)
        default: break
        }
        lock.withLock { peer }?.send(message.encoded(), on: RemoteScreenChannel.control)
    }

    public func send(_ message: RemoteScreenPointerMessage) {
        let now = seconds()
        let ready = lock.withLock { throttle.offer(message, at: now) }
        sendPointer(ready)
        scheduleFlush()
    }

    /// Ends the session here (the app also tells the Mac with `device.screen.v1.disconnect`).
    public func close() { finish(.closed) }

    // MARK: - Internals

    private func seconds() -> TimeInterval {
        let elapsed = ContinuousClock.now - epoch
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    private func sendPointer(_ messages: [RemoteScreenPointerMessage]) {
        guard !messages.isEmpty, let peer = lock.withLock({ peer }) else { return }
        for message in messages { peer.send(message.encoded(), on: RemoteScreenChannel.pointer) }
    }

    private func flushPointer(all: Bool) {
        let now = seconds()
        let ready = lock.withLock { all ? throttle.drain() : throttle.flush(at: now) }
        sendPointer(ready)
    }

    private func scheduleFlush() {
        let schedule = lock.withLock { () -> Bool in
            guard throttle.hasPending, !flushScheduled else { return false }
            flushScheduled = true
            return true
        }
        guard schedule else { return }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + RemoteScreenPointerThrottle.interval) { [weak self] in
            guard let self else { return }
            lock.withLock { flushScheduled = false }
            flushPointer(all: false)
            scheduleFlush()
        }
    }

    private func received(_ data: Data) {
        guard let message = try? RemoteScreenControlMessage(data: data) else { return }
        switch message {
        case .bye(let reason):
            finish(reason == "displaced" ? .displaced : .lost)
        case .pong(let sent):
            let now = Date().timeIntervalSince1970 * 1000
            lock.withLock { roundTrip = max(now - sent, 0) }
        default:
            events.message(message)
        }
    }

    private func channelsOpened() {
        lock.withLock { linkOpen = true }
        send(.hello(clientName: clientName, version: RemoteScreenRPC.protocolVersion))
        updateConnected()
    }

    private func peerChanged(_ state: ScreenPeerState) {
        switch state {
        case .connected:
            lock.withLock {
                iceConnected = true
                interruption?.cancel()
                interruption = nil
            }
            updateConnected()
        case .disconnected:
            let started = lock.withLock { () -> Bool in
                iceConnected = false
                guard case .connected = current, interruption == nil else { return false }
                current = .interrupted
                interruption = Task { [weak self] in
                    try? await Task.sleep(for: Self.interruptionLimit)
                    guard !Task.isCancelled else { return }
                    self?.finish(.lost)
                }
                return true
            }
            if started { events.state(.interrupted) }
        case .failed, .closed:
            finish(.lost)
        case .new, .connecting:
            break
        }
    }

    private func updateConnected() {
        let changed = lock.withLock { () -> Bool in
            guard linkOpen, iceConnected else { return false }
            switch current {
            case .connecting, .interrupted:
                current = .connected
                return true
            case .connected, .ended:
                return false
            }
        }
        if changed { events.state(.connected) }
    }

    private func startTimers() {
        let link = Task { [weak self] in
            try? await Task.sleep(for: Self.linkTimeout)
            guard !Task.isCancelled, let self else { return }
            if case .connecting = state { finish(.unreachable) }
        }
        let ping = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pingInterval)
                guard let self, !Task.isCancelled else { return }
                if case .connected = state { send(.ping(Date().timeIntervalSince1970 * 1000)) }
            }
        }
        lock.withLock { timers += [link, ping] }
    }

    private func finish(_ ending: Ending) {
        let (peer, tasks) = lock.withLock { () -> (ScreenPeer?, [Task<Void, Never>]) in
            if case .ended = current { return (nil, []) }
            current = .ended(ending)
            let tasks = timers + [interruption].compactMap { $0 }
            timers = []
            interruption = nil
            defer { self.peer = nil }
            return (self.peer, tasks)
        }
        guard peer != nil || !tasks.isEmpty || isEnded(ending) else { return }
        for task in tasks { task.cancel() }
        relay.attach(nil)
        peer?.close()
        events.state(.ended(ending))
    }

    private func isEnded(_ ending: Ending) -> Bool {
        if case .ended(let now) = state { return now == ending }
        return false
    }
}

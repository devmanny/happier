import CoreGraphics
import CoreVideo
import Foundation
import HappierKit
@testable import HappierScreenKit
import Testing
@preconcurrency import WebRTC

/// A viewer and a Mac host in one process, over a real WebRTC link on loopback: negotiation through
/// the RPC shapes, H.264 video of an ultrawide-sized screen, input reaching the Mac, and release of
/// everything held when the viewer goes away. Capture and input injection are the faked boundaries.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ScreenLoopbackTests {
    static let ultrawide = RemoteScreenDisplay(id: 7, name: "Ultrawide", width: 3440, height: 1440, scale: 1, main: true)
    static let bounds = CGRect(x: 0, y: 0, width: 3440, height: 1440)

    @Test func viewerSeesTheScreenAndControlsTheMac() async throws {
        let rig = Rig(display: Self.ultrawide)
        let viewer = await rig.viewer(named: "iPad")
        let response = try await viewer.session.connect(clientId: "ipad-1", idiom: .pad,
                                                        viewport: .init(w: 1180, h: 820, scale: 2), through: rig.connect)
        #expect(response.display == Self.ultrawide)
        #expect(response.canControl)
        // H.264 first, at level 5.2: at WebRTC's default 3.1 the encoder sends nothing this size (Phase 0).
        #expect(Self.firstVideoCodec(in: response.answerSdp)?.hasPrefix("H264") == true)
        #expect(response.answerSdp.contains("profile-level-id=42e034") || response.answerSdp.contains("profile-level-id=640c34"))

        try await until("the link opens") { viewer.session.state == .connected }
        try await until("frames arrive") { viewer.session.framesReceived >= 3 }
        #expect(viewer.events.videoSizes.last == CGSize(width: 3440, height: 1440))
        try await until("the Mac welcomes the viewer") { viewer.events.messages.contains { if case .welcome = $0 { true } else { false } } }

        viewer.session.send(RemoteScreenPointerMessage.move(CGPoint(x: 0.5, y: 0.25)))
        viewer.session.send(.button(.left, down: true, at: CGPoint(x: 0.5, y: 0.25), clicks: 1, modifiers: []))
        viewer.session.send(.button(.left, down: false, at: CGPoint(x: 0.5, y: 0.25), clicks: 1, modifiers: []))
        for message in RemoteScreenKeymap.Shortcut.spotlight.messages { viewer.session.send(message) }
        // A held key repeats: the viewer sends its down again (the Mac sends key repeats; the iPad
        // repeats itself), and the Mac posts each one.
        viewer.session.send(.key(code: RemoteScreenKeymap.Key.delete, down: true, modifiers: []))
        viewer.session.send(.key(code: RemoteScreenKeymap.Key.delete, down: true, modifiers: []))
        viewer.session.send(.key(code: RemoteScreenKeymap.Key.delete, down: false, modifiers: []))
        viewer.session.send(.text("hola"))
        viewer.session.send(.clipboard("copiado"))
        try await until("input reaches the Mac") { rig.input.events.contains(.clipboard("copiado")) }

        let events = rig.input.events
        // The pointer and control channels are separate streams: the move may land before or after the press.
        #expect(events.contains { if case .move(CGPoint(x: 1720, y: 360), _) = $0 { true } else { false } })
        #expect(events.contains(.button(.left, down: true, at: CGPoint(x: 1720, y: 360), clicks: 1)))
        #expect(events.contains(.button(.left, down: false, at: CGPoint(x: 1720, y: 360), clicks: 1)))
        #expect(events.contains(.key(RemoteScreenKeymap.Key.space, down: true, modifiers: .command)))
        #expect(events.contains(.key(RemoteScreenKeymap.Key.space, down: false, modifiers: .command)))
        #expect(events.contains(.text("hola")))
        #expect(events.filter { $0 == .key(RemoteScreenKeymap.Key.delete, down: true, modifiers: []) }.count == 2)
        #expect(events.filter { $0 == .key(RemoteScreenKeymap.Key.delete, down: false, modifiers: []) }.count == 1)
        #expect(rig.viewerChanges.contains { $0?.clientName == "iPad" })

        viewer.session.close()
        try await rig.host.handle(.disconnect, params: JSONValue.from(RemoteScreenDisconnectRequest(sessionId: response.sessionId)))
            .expectOK()
        #expect(rig.host.viewer == nil)
        try await until("capture stops") { rig.sources.allSatisfy(\.stopped) }
    }

    /// From the whole screen to the small window and back: a Mac where nothing moves sends no new frames, and
    /// the view that goes away does so after the next one is there.
    @Test @MainActor func aViewThatComesLaterShowsTheLastPicture() throws {
        let relay = ScreenFrameRelay { _ in }
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 36, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: try #require(made)), rotation: ._0, timeStampNs: 1)
        let whole = ScreenVideoRenderer(), small = ScreenVideoRenderer()
        relay.attach(whole)
        relay.renderFrame(frame)
        #expect(whole.framesShown == 1)
        relay.attach(small)
        #expect(small.framesShown == 1)
        relay.detach(whole)
        relay.renderFrame(frame)
        #expect(small.framesShown == 2 && whole.framesShown == 1)
        relay.detach(small)
        relay.renderFrame(frame)
        #expect(small.framesShown == 2)
    }

    /// The codec of the first payload type on the answer's video line.
    static func firstVideoCodec(in sdp: String) -> String? {
        let lines = sdp.split(whereSeparator: \.isNewline).map(String.init)
        guard let media = lines.first(where: { $0.hasPrefix("m=video") }), let payload = media.split(separator: " ").dropFirst(3).first,
              let map = lines.first(where: { $0.hasPrefix("a=rtpmap:\(payload) ") }) else { return nil }
        return map.split(separator: " ").last.map(String.init)
    }

    @Test func whatTheViewerHeldIsReleasedWhenItGoes() async throws {
        let rig = Rig(display: RemoteScreenDisplay(id: 1, name: "Built-in", width: 640, height: 400, scale: 2, main: true))
        let viewer = await rig.viewer(named: "iPhone")
        try await viewer.session.connect(clientId: "iphone-1", idiom: .phone, viewport: .init(w: 390, h: 844, scale: 3), through: rig.connect)
        try await until("the link opens") { viewer.session.state == .connected }

        viewer.session.send(.key(code: 0x37, down: true, modifiers: .command))
        viewer.session.send(.key(code: 0x00, down: true, modifiers: .command))
        viewer.session.send(.button(.left, down: true, at: CGPoint(x: 0.1, y: 0.1), clicks: 1, modifiers: .command))
        try await until("the presses arrive") { rig.input.events.count >= 3 }

        // The viewer vanishes without letting go (app killed, network gone).
        viewer.session.close()
        try await until("the Mac lets go") { rig.host.viewer == nil }
        let releases = rig.input.events.dropFirst(3)
        #expect(Array(releases) == [
            .key(0x00, down: false, modifiers: []),
            .key(0x37, down: false, modifiers: []),
            .button(.left, down: false, at: CGPoint(x: 320, y: 200), clicks: 1),
        ])
    }

    /// Bigger letters while someone watches from a phone: the picture and the clicks follow the new size, and the
    /// Mac gets its own back when they leave, however they leave.
    @Test func aViewerChangesTheSizeAndTheMacGetsItsOwnBack() async throws {
        let small = RemoteScreenSize(width: 1720, height: 720, retina: true)
        var display = Self.ultrawide
        display.sizes = [.init(width: 3440, height: 1440), small]
        let rig = Rig(display: display)
        let viewer = await rig.viewer(named: "iPhone")
        let response = try await viewer.session.connect(clientId: "iphone-1", idiom: .phone, viewport: .init(w: 956, h: 440, scale: 3), through: rig.connect)
        #expect(response.display.sizes?.contains(small) == true)
        try await until("the link opens") { viewer.session.state == .connected }

        viewer.session.send(.resolution(small))
        try await until("the viewer is told") {
            viewer.events.messages.contains { if case .display(let now) = $0 { now.width == 1720 && now.original == .init(width: 3440, height: 1440) } else { false } }
        }
        try await until("the picture has the new size") { viewer.events.videoSizes.last == CGSize(width: 3440, height: 1440) && rig.sources.count == 2 }
        viewer.session.send(.button(.left, down: true, at: CGPoint(x: 0.5, y: 0.5), clicks: 1, modifiers: []))
        viewer.session.send(.button(.left, down: false, at: CGPoint(x: 0.5, y: 0.5), clicks: 1, modifiers: []))
        try await until("a click lands where it looks") { rig.input.events.contains(.button(.left, down: true, at: CGPoint(x: 860, y: 360), clicks: 1)) }

        // Another device takes over: it finds the Mac as it was.
        let second = await rig.viewer(named: "iPad")
        let next = try await second.session.connect(clientId: "ipad-1", idiom: .pad, viewport: .init(w: 1180, h: 820, scale: 2), through: rig.connect)
        #expect(next.display.width == 3440 && next.display.original == nil)
        #expect(rig.resizes == [small, nil])

        try await until("the second link opens") { second.session.state == .connected }
        second.session.send(.resolution(small))
        try await until("it changes again") { rig.resizes.count == 3 }
        second.session.close()
        try await until("the Mac gets its own back") { rig.resizes == [small, nil, small, nil] }
    }

    /// A monitor turned off after ten minutes isn't a Mac without one (Manny's Studio, 29 Dec 2026): macOS leaves
    /// it out of its list until something wakes it.
    @Test func aSleepingDisplayIsWokenForWhoeverArrives() async throws {
        let rig = Rig(display: Self.ultrawide, shown: [])
        rig.onWake = { rig in
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                rig.show([Self.ultrawide])
            }
        }
        let viewer = await rig.viewer(named: "iPhone")
        let response = try await viewer.session.connect(clientId: "iphone-1", idiom: .phone, viewport: .init(w: 956, h: 440, scale: 3), through: rig.connect)
        #expect(response.display == Self.ultrawide)
        #expect(rig.wakes == ["iPhone"])
        viewer.session.close()
    }

    @Test func aMacWithNoDisplayAtAllSaysSoAfterTryingToWakeIt() async throws {
        let rig = Rig(display: Self.ultrawide, shown: [])
        let viewer = await rig.viewer(named: "iPhone")
        await #expect(throws: RemoteScreenError.self) {
            try await viewer.session.connect(clientId: "iphone-1", idiom: .phone, viewport: .init(w: 956, h: 440, scale: 3), through: rig.connect)
        }
        #expect(rig.wakes == ["iPhone"] && rig.host.viewer == nil)
    }

    /// While a monitor comes on, macOS may stand in a display of its own for a moment; and one can be unplugged
    /// or turned off with someone watching.
    @Test func thePictureFollowsTheDisplaysAsTheyComeAndGo() async throws {
        let standIn = RemoteScreenDisplay(id: 1, name: "Stand-in", width: 1920, height: 1080, scale: 1, main: true)
        let rig = Rig(display: Self.ultrawide, shown: [standIn])
        let viewer = await rig.viewer(named: "iPhone")
        let response = try await viewer.session.connect(clientId: "iphone-1", idiom: .phone, viewport: .init(w: 956, h: 440, scale: 3), through: rig.connect)
        #expect(response.display == standIn)
        try await until("the link opens") { viewer.session.state == .connected }

        rig.show([Self.ultrawide])
        try await until("the viewer sees the monitor") { viewer.events.messages.contains(.display(Self.ultrawide)) }
        viewer.session.send(.button(.left, down: true, at: CGPoint(x: 0.5, y: 0.5), clicks: 1, modifiers: []))
        viewer.session.send(.button(.left, down: false, at: CGPoint(x: 0.5, y: 0.5), clicks: 1, modifiers: []))
        try await until("a click lands on it") { rig.input.events.contains(.button(.left, down: true, at: CGPoint(x: 1720, y: 720), clicks: 1)) }
        #expect(rig.sources.count == 2)

        // Nothing changed: the picture isn't started again.
        rig.host.displaysChanged()
        // Off and on again, the same one: what was capturing it stopped with it.
        rig.show([])
        rig.show([Self.ultrawide])
        try await until("the picture comes back") { rig.sources.count == 3 }
        viewer.session.close()
    }

    @Test func aSizeTheDisplayRefusesLeavesEverythingAsItWas() async throws {
        let rig = Rig(display: Self.ultrawide)
        let viewer = await rig.viewer(named: "iPhone")
        try await viewer.session.connect(clientId: "iphone-1", idiom: .phone, viewport: .init(w: 956, h: 440, scale: 3), through: rig.connect)
        try await until("the link opens") { viewer.session.state == .connected }
        viewer.session.send(.resolution(.init(width: 123, height: 45)))
        try await until("the Mac says so") { viewer.events.messages.contains { if case .notice("resolution_failed", _) = $0 { true } else { false } } }
        #expect(rig.sources.count == 1)
        viewer.session.close()
        try await until("it ends") { rig.host.viewer == nil }
        #expect(rig.resizes.isEmpty)
    }

    @Test func aNewViewerDisplacesTheOldOne() async throws {
        let rig = Rig(display: RemoteScreenDisplay(id: 1, name: "Built-in", width: 640, height: 400, scale: 2, main: true))
        let first = await rig.viewer(named: "iPhone")
        try await first.session.connect(clientId: "iphone-1", idiom: .phone, viewport: .init(w: 390, h: 844, scale: 3), through: rig.connect)
        try await until("the first link opens") { first.session.state == .connected }

        let status = try RemoteScreenRPC.decodeResult(RemoteScreenStatus.self, from: await rig.host.handle(.status, params: [:]))
        #expect(status.busy == .init(clientName: "iPhone"))

        let second = await rig.viewer(named: "Mac")
        try await second.session.connect(clientId: "mac-1", idiom: .mac, viewport: .init(w: 1440, h: 900, scale: 2), through: rig.connect)
        try await until("the first viewer is told") { first.session.state == .ended(.displaced) }
        try await until("the second link opens") { second.session.state == .connected }
        #expect(rig.host.viewer?.clientName == "Mac")
        second.session.close()
    }

    @Test func refusesWithoutScreenRecordingAndAsksForARestart() async throws {
        let rig = Rig(display: Self.ultrawide, permissions: .init(screen: false, accessibility: true))
        let viewer = await rig.viewer(named: "iPad")
        await #expect(throws: RemoteScreenError.self) {
            try await viewer.session.connect(clientId: "ipad-1", idiom: .pad, viewport: .init(w: 1180, h: 820, scale: 2), through: rig.connect)
        }
        #expect(viewer.session.state == .ended(.refused("This Mac hasn't allowed Happier Screen to record the screen yet.")))
        #expect(rig.restartsAsked == 1)
        #expect(rig.host.viewer == nil)
    }

    @Test func refusesARepeatedConnect() async throws {
        let rig = Rig(display: Self.ultrawide)
        let request = RemoteScreenConnectRequest(clientId: "x", clientName: "x", idiom: .pad, viewport: .init(w: 1, h: 1, scale: 1),
                                                 offerSdp: "not an offer", nonce: "same")
        let params = try JSONValue.from(request)
        let first = await rig.host.handle(.connect, params: params)
        #expect(first["errorCode"]?.stringValue == RemoteScreenError.Code.negotiationFailed.rawValue)
        let again = await rig.host.handle(.connect, params: params)
        #expect(again["errorCode"]?.stringValue == RemoteScreenError.Code.replayedRequest.rawValue)
    }

    @Test func withoutAccessibilityTheViewerOnlyWatches() async throws {
        let rig = Rig(display: RemoteScreenDisplay(id: 1, name: "Built-in", width: 640, height: 400, scale: 2, main: true),
                      permissions: .init(screen: true, accessibility: false))
        let viewer = await rig.viewer(named: "iPad")
        let response = try await viewer.session.connect(clientId: "ipad-1", idiom: .pad, viewport: .init(w: 1180, h: 820, scale: 2),
                                                        through: rig.connect)
        #expect(!response.canControl)
        #expect(response.missing == [.accessibility])
        try await until("the link opens") { viewer.session.state == .connected }
        viewer.session.send(.key(code: 0x00, down: true, modifiers: []))
        try await until("the Mac says why") {
            viewer.events.messages.contains { if case .notice("control_unavailable", _) = $0 { true } else { false } }
        }
        #expect(rig.input.events.isEmpty)
        viewer.session.close()
    }

    /// With servers set up, each end sends its description once it carries what they are for; it
    /// doesn't wait for WebRTC to finish with every network interface (`ScreenPeer.isReadyToSend`).
    @Test func aDescriptionGoesOutOnceItCarriesTheFurthestReachingCandidate() {
        let stun = RemoteScreenIceServer(urls: ["stun:turn.example.com:3478"])
        let turn = RemoteScreenIceServer(urls: ["turn:turn.example.com:3478?transport=udp"], username: "1765386400:iPhone", credential: "c2lnbmVk")
        // No servers: gathering completes on its own, in milliseconds.
        #expect(!ScreenPeer.isReadyToSend(gatheringComplete: false, gathered: [.host], servers: []))
        #expect(ScreenPeer.isReadyToSend(gatheringComplete: true, gathered: [.host], servers: []))
        // TURN: the relayed address.
        #expect(!ScreenPeer.isReadyToSend(gatheringComplete: false, gathered: [.host, .reflexive], servers: [stun, turn]))
        #expect(ScreenPeer.isReadyToSend(gatheringComplete: false, gathered: [.host, .reflexive, .relay], servers: [stun, turn]))
        // STUN alone: the public address.
        #expect(!ScreenPeer.isReadyToSend(gatheringComplete: false, gathered: [.host], servers: [stun]))
        #expect(ScreenPeer.isReadyToSend(gatheringComplete: false, gathered: [.host, .reflexive], servers: [stun]))
        // Servers that never answer: whatever WebRTC ends up with.
        #expect(ScreenPeer.isReadyToSend(gatheringComplete: true, gathered: [.host], servers: [stun, turn]))

        #expect(ScreenCandidateKind.kinds(in: "a=candidate:1 1 udp 2122260223 192.168.1.20 61000 typ host generation 0\r\n"
            + "a=candidate:2 1 udp 41885439 203.0.113.7 49170 typ relay raddr 198.51.100.4 rport 5000 generation 0\r\n") == [.host, .relay])
    }

    /// Phase 3: a viewer on another network gets the relay's STUN and TURN with the Mac's status
    /// and, when nothing direct works (mobile data), reaches the Mac through TURN alone. A second
    /// relay address that never answers (192.0.2.1 is reserved for examples) stands for the
    /// network interface that can't reach the relay: it must not hold the connection up. Needs a
    /// coturn to go through, so it runs when one is named in the environment:
    /// `HAPPIER_TEST_TURN_URL` (`turn:192.168.1.10:3478?transport=udp`) and `HAPPIER_TEST_TURN_SECRET`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["HAPPIER_TEST_TURN_URL"] != nil))
    func theViewerReachesTheMacThroughTheRelayAlone() async throws {
        let environment = ProcessInfo.processInfo.environment
        let config = RemoteScreenIceConfig(turn: .init(urls: [try #require(environment["HAPPIER_TEST_TURN_URL"]), "turn:192.0.2.1:3478?transport=udp"],
                                                       secret: try #require(environment["HAPPIER_TEST_TURN_SECRET"])))
        let rig = Rig(display: Self.ultrawide, iceServers: { config.servers(label: "loopback") })
        let viewer = await rig.viewer(named: "iPhone")
        let status = try RemoteScreenRPC.decodeResult(RemoteScreenStatus.self, from: await rig.host.handle(.status, params: [:]))
        #expect(status.iceServers.first?.username != nil)

        let started = ContinuousClock.now
        let response = try await viewer.session.connect(clientId: "iphone-1", idiom: .phone, viewport: .init(w: 390, h: 844, scale: 3),
                                                        iceServers: status.iceServers, relayOnly: true, through: rig.connect)
        try await until("the link opens through the relay") { viewer.session.state == .connected }
        // Waiting out the silent address would take `gatheringLimit` at each end.
        #expect(ContinuousClock.now - started < ScreenPeer.gatheringLimit)
        try await until("frames arrive through the relay") { viewer.session.framesReceived >= 3 }
        viewer.session.send(.button(.left, down: true, at: CGPoint(x: 0.5, y: 0.5), clicks: 1, modifiers: []))
        try await until("a click arrives through the relay") { rig.input.events.contains(.button(.left, down: true, at: CGPoint(x: 1720, y: 720), clicks: 1)) }

        viewer.session.close()
        try await rig.host.handle(.disconnect, params: JSONValue.from(RemoteScreenDisconnectRequest(sessionId: response.sessionId)))
            .expectOK()
    }
}

// MARK: - Rig

private func until(_ what: String, timeout: Duration = .seconds(20), _ condition: @Sendable () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Timed out waiting until \(what)")
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}

private extension JSONValue {
    func expectOK() { #expect(self["ok"]?.boolValue == true) }
}

private final class Rig: @unchecked Sendable {
    let host: ScreenHostService
    let input: RecordingInput
    private let lock = NSLock()
    private var _sources: [SyntheticScreen] = []
    private var _viewerChanges: [ScreenHostService.Viewer?] = []
    private var _restarts = 0
    private var _shown: [RemoteScreenDisplay]
    private var _resizes: [RemoteScreenSize?] = []
    private var _wakes: [String] = []
    private var _onWake: (@Sendable (Rig) -> Void)?

    /// Who the Mac's displays were woken for.
    var wakes: [String] { lock.withLock { _wakes } }
    var onWake: (@Sendable (Rig) -> Void)? {
        get { lock.withLock { _onWake } }
        set { lock.withLock { _onWake = newValue } }
    }

    /// The displays macOS lists from now on, as it tells the helper.
    func show(_ displays: [RemoteScreenDisplay]) {
        lock.withLock { _shown = displays }
        host.displaysChanged()
    }

    /// The sizes the Mac's display took, in order (nil: its own again).
    var resizes: [RemoteScreenSize?] { lock.withLock { _resizes } }
    var sources: [SyntheticScreen] { lock.withLock { _sources } }
    var viewerChanges: [ScreenHostService.Viewer?] { lock.withLock { _viewerChanges } }
    var restartsAsked: Int { lock.withLock { _restarts } }

    /// `shown`: what macOS lists at first, when it isn't just `display`.
    init(display: RemoteScreenDisplay, shown first: [RemoteScreenDisplay]? = nil,
         permissions: RemoteScreenPermissions = .init(screen: true, accessibility: true),
         iceServers: @escaping @Sendable () -> [RemoteScreenIceServer] = { [] }) {
        let box = WeakRig()
        let input = RecordingInput()
        self.input = input
        _shown = first ?? [display]
        let shown: @Sendable () -> [RemoteScreenDisplay] = { box.rig.map { rig in rig.lock.withLock { rig._shown } } ?? [] }
        host = ScreenHostService(environment: .init(
            hostVersion: "test",
            status: { (shown(), permissions) },
            bounds: { id in shown().first { $0.id == id }.map { CGRect(origin: .zero, size: $0.size) } },
            makeSource: {
                let source = SyntheticScreen()
                box.rig?.lock.withLock { box.rig?._sources.append(source) }
                return source
            },
            input: input,
            wake: { name in
                guard let rig = box.rig else { return }
                rig.lock.withLock { rig._wakes.append(name) }
                rig.onWake?(rig)
            },
            wakeTimeout: .seconds(2),
            resize: { _, size in
                guard let rig = box.rig else { return false }
                return rig.lock.withLock {
                    if let size, display.sizes?.contains(size) != true { return false }
                    rig._resizes.append(size)
                    var next = display
                    if let size {
                        next.width = Double(size.width)
                        next.height = Double(size.height)
                        next.scale = size.retina ? 2 : 1
                        next.original = .init(width: Int(display.width), height: Int(display.height))
                    }
                    rig._shown = [next]
                    return true
                }
            },
            iceServers: iceServers,
            viewerChanged: { viewer in box.rig?.lock.withLock { box.rig?._viewerChanges.append(viewer) } },
            screenPermissionMissing: { box.rig?.lock.withLock { box.rig?._restarts += 1 } }))
        box.rig = self
    }

    /// The relay hop, as the app and the helper make it: params and results through JSON.
    var connect: ScreenViewerSession.Connect {
        { [host] request in
            let result = await host.handle(.connect, params: try JSONValue.from(request))
            return try RemoteScreenRPC.decodeResult(RemoteScreenConnectResponse.self, from: result)
        }
    }

    @MainActor
    func viewer(named name: String) -> (session: ScreenViewerSession, events: ViewerEvents) {
        let events = ViewerEvents()
        let session = ScreenViewerSession(clientName: name, events: .init(
            state: { events.append(state: $0) },
            message: { events.append(message: $0) },
            videoSize: { events.append(size: $0) }))
        session.attach(ScreenVideoRenderer())
        return (session, events)
    }
}

private final class WeakRig: @unchecked Sendable {
    weak var rig: Rig?
}

private final class ViewerEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var _states: [ScreenViewerSession.State] = []
    private var _messages: [RemoteScreenControlMessage] = []
    private var _sizes: [CGSize] = []

    var messages: [RemoteScreenControlMessage] { lock.withLock { _messages } }
    var videoSizes: [CGSize] { lock.withLock { _sizes } }

    func append(state: ScreenViewerSession.State) { lock.withLock { _states.append(state) } }
    func append(message: RemoteScreenControlMessage) { lock.withLock { _messages.append(message) } }
    func append(size: CGSize) { lock.withLock { _sizes.append(size) } }
}

private final class RecordingInput: ScreenInputSink, @unchecked Sendable {
    enum Event: Equatable {
        case move(CGPoint, dragging: RemoteScreenMouseButton?)
        case button(RemoteScreenMouseButton, down: Bool, at: CGPoint, clicks: Int)
        case scroll(dx: Double, dy: Double, at: CGPoint)
        case key(UInt16, down: Bool, modifiers: RemoteScreenModifiers)
        case text(String)
        case clipboard(String)
    }

    private let lock = NSLock()
    private var _events: [Event] = []
    var events: [Event] { lock.withLock { _events } }
    private func record(_ event: Event) { lock.withLock { _events.append(event) } }

    func move(to point: CGPoint, dragging button: RemoteScreenMouseButton?) { record(.move(point, dragging: button)) }
    func button(_ button: RemoteScreenMouseButton, down: Bool, at point: CGPoint, clicks: Int, modifiers: RemoteScreenModifiers) {
        record(.button(button, down: down, at: point, clicks: clicks))
    }
    func scroll(dx: Double, dy: Double, at point: CGPoint, inFocus: Bool) { record(.scroll(dx: dx, dy: dy, at: point)) }
    func key(_ code: UInt16, down: Bool, modifiers: RemoteScreenModifiers) { record(.key(code, down: down, modifiers: modifiers)) }
    func type(_ text: String) { record(.text(text)) }
    func setClipboard(_ text: String) { record(.clipboard(text)) }
}

/// Synthetic NV12 frames at the display's pixel size: a desktop-like background with a moving block,
/// at 30 fps, so the encoder has something that changes.
private final class SyntheticScreen: ScreenFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var _stopped = false
    var stopped: Bool { lock.withLock { _stopped } }

    func start(display: RemoteScreenDisplay, into sink: ScreenFrameSink) async throws {
        let width = Int(display.pixelSize.width), height = Int(display.pixelSize.height)
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard let pool else { throw CancellationError() }
        nonisolated(unsafe) let framePool = pool
        let task = Task.detached {
            var frame = 0
            while !Task.isCancelled {
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, framePool, &buffer)
                if let buffer {
                    Self.paint(buffer, frame: frame)
                    sink.push(buffer)
                }
                frame += 1
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
        lock.withLock { self.task = task }
    }

    func stop() async {
        let task = lock.withLock { () -> Task<Void, Never>? in
            _stopped = true
            defer { self.task = nil }
            return self.task
        }
        task?.cancel()
    }

    private static func paint(_ buffer: CVPixelBuffer, frame: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) else { return }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let blockX = (frame * 16) % max(width - 200, 1)
        for row in 0..<height {
            let line = y + row * yStride
            line.update(repeating: UInt8(60 + row * 100 / height), count: width)
            if row >= height / 4, row < height / 4 + 150 { (line + blockX).update(repeating: 235, count: min(200, width - blockX)) }
        }
        for row in 0..<(height / 2) { (uv + row * uvStride).update(repeating: 128, count: width) }
    }
}

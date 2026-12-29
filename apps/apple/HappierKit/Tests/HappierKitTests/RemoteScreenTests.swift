import Foundation
import Testing
@testable import HappierKit

/// Remote screen (plan `pantalla-remota.md`): the protocol, the replay window, the geometry and
/// gestures of the viewer, the keyboard map, and what the Mac's helper reads from the CLI.
@Suite struct RemoteScreenTests {
    private static func close(_ a: CGFloat, _ b: CGFloat, _ tolerance: CGFloat = 0.0001) -> Bool { abs(a - b) <= tolerance }
    private static func close(_ a: CGPoint, _ b: CGPoint, _ tolerance: CGFloat = 0.0001) -> Bool {
        close(a.x, b.x, tolerance) && close(a.y, b.y, tolerance)
    }

    private static let display = RemoteScreenDisplay(id: 1, name: "LG HDR WQHD", width: 3440, height: 1440, scale: 1, main: true)

    // MARK: - RPC

    @Test func namesTheThreeMethodsUnderTheMachine() {
        #expect(RemoteScreenRPC.name(.connect) == "device.screen.v1.connect")
        #expect(RemoteScreenRPC.registration(machineId: "m1", .status) == "m1:device.screen.v1.status")
        #expect(RemoteScreenRPC.registrations(machineId: "m1")
            == ["m1:device.screen.v1.status", "m1:device.screen.v1.connect", "m1:device.screen.v1.disconnect"])
        #expect(RemoteScreenRPC.parse(method: "m1:device.screen.v1.disconnect")?.machineId == "m1")
        #expect(RemoteScreenRPC.parse(method: "m1:device.screen.v1.disconnect")?.method == .disconnect)
        #expect(RemoteScreenRPC.parse(method: "m1:device.screen.v1.other") == nil)
        #expect(RemoteScreenRPC.parse(method: "device.screen.v1.status") == nil)
        #expect(RemoteScreenRPC.parse(method: "m1:device.browser.v1.host") == nil)
    }

    @Test func connectRoundTripsThroughTheWireShape() throws {
        let sent = Date(timeIntervalSince1970: 1_765_300_000)
        let request = RemoteScreenConnectRequest(
            clientId: "c1", clientName: "iPad", idiom: .pad, viewport: .init(w: 1366, h: 1024, scale: 2),
            offerSdp: "v=0\r\n", now: sent, nonce: "n1")
        let json = try JSONValue.from(request)
        #expect(json["idiom"]?.stringValue == "pad")
        #expect(json["viewport"]?["w"]?.doubleValue == 1366)
        #expect(json["ts"]?.doubleValue == 1_765_300_000_000)
        #expect(try RemoteScreenRPC.decodeParams(RemoteScreenConnectRequest.self, from: json) == request)

        let response = RemoteScreenConnectResponse(sessionId: "s1", answerSdp: "v=0\r\n", display: Self.display,
                                                   canControl: false, missing: [.accessibility])
        let result = try RemoteScreenRPC.success(response)
        #expect(result["ok"]?.boolValue == true)
        #expect(result["missing"] == ["accessibility"])
        #expect(try RemoteScreenRPC.decodeResult(RemoteScreenConnectResponse.self, from: result) == response)
    }

    @Test func aRefusalComesBackAsItsError() {
        let refused = RemoteScreenRPC.failure(.init(.screenPermissionMissing, "Screen Recording is off"))
        #expect(refused["ok"]?.boolValue == false)
        #expect(throws: RemoteScreenError(.screenPermissionMissing, "Screen Recording is off")) {
            try RemoteScreenRPC.decodeResult(RemoteScreenStatus.self, from: refused)
        }
        // An unknown code from a newer host still reads as a refusal.
        #expect(throws: RemoteScreenError(.unavailable, "nope")) {
            try RemoteScreenRPC.decodeResult(RemoteScreenStatus.self, from: ["ok": false, "errorCode": "new_code", "error": "nope"])
        }
        #expect(throws: RemoteScreenError.self) {
            try RemoteScreenRPC.decodeParams(RemoteScreenConnectRequest.self, from: ["clientId": "c1"])
        }
    }

    @Test func statusReadsWithoutTheOptionalParts() throws {
        let status = try RemoteScreenRPC.decodeResult(RemoteScreenStatus.self, from: [
            "ok": true, "hostVersion": "1.0 (1)", "protocolVersion": 1,
            "displays": [["id": 1, "name": "Built-in", "width": 1512, "height": 982, "scale": 2, "main": true]],
            "permissions": ["screen": true, "accessibility": false],
        ])
        #expect(status.busy == nil)
        #expect(status.features == [])
        #expect(status.iceServers == [])
        #expect(status.permissions.missing == [.accessibility])
        #expect(status.displays.first?.pixelSize == CGSize(width: 3024, height: 1964))
        #expect(status.mainDisplay?.name == "Built-in")
    }

    @Test func refusesOldAndRepeatedConnects() throws {
        var guardWindow = RemoteScreenReplayGuard()
        let now = Date(timeIntervalSince1970: 1_765_300_000)
        let ms = now.timeIntervalSince1970 * 1000
        func refusal(_ nonce: String, _ ts: Double, _ at: Date) -> RemoteScreenError.Code? {
            do { try guardWindow.admit(nonce: nonce, ts: ts, now: at); return nil } catch { return error.code }
        }
        #expect(refusal("a", ms - 30_000, now) == nil)
        #expect(refusal("a", ms, now.addingTimeInterval(10)) == .replayedRequest)
        #expect(refusal("b", ms - 61_000, now) == .staleRequest)
        // A clock ahead of the Mac's by more than a minute is refused too.
        #expect(refusal("c", ms + 61_000, now) == .staleRequest)
        #expect(refusal("", ms, now) == .invalidRequest)
        // Nonces are forgotten after five minutes (by then their ts is stale anyway).
        try guardWindow.admit(nonce: "d", ts: ms + 301_000, now: now.addingTimeInterval(301))
        #expect(guardWindow.remembered == 1)
    }

    // MARK: - Channel messages

    @Test func controlMessagesRoundTrip() throws {
        let messages: [RemoteScreenControlMessage] = [
            .hello(clientName: "iPhone", version: 1),
            .key(code: 0x24, down: true, modifiers: [.command, .shift]),
            .text("ñandú á"),
            .button(.right, down: false, at: CGPoint(x: 0.25, y: 0.75), clicks: 2, modifiers: [.option]),
            .clipboard("copiado"),
            .resolution(.match, viewport: .init(w: 1366, h: 1024, scale: 2)),
            .resolution(.keep, viewport: nil),
            .quality(fps: 30, maxKbps: 5_000),
            .selectDisplay(2),
            .ping(12.5),
            .welcome(display: Self.display, canControl: false, missing: [.accessibility]),
            .display(Self.display),
            .pong(12.5),
            .notice(code: "clipboard_too_big", message: "Too big"),
            .bye(reason: "displaced"),
        ]
        for message in messages {
            #expect(try RemoteScreenControlMessage(data: message.encoded()) == message)
        }
        #expect(try JSONValue.parse(RemoteScreenControlMessage.key(code: 0, down: true, modifiers: [.command]).encoded())["t"] == "key")
    }

    @Test func aClipboardAtTheLimitFitsOneDataChannelMessage() throws {
        // WebRTC data channels carry messages of up to 256 KiB (`a=max-message-size:262144`), and
        // JSON escaping doubles text made of quotes.
        let quotes = String(repeating: "\"", count: RemoteScreenControlMessage.maxClipboard)
        #expect(RemoteScreenControlMessage.clipboard(quotes).encoded().count <= 262_144)
        let tooBig = String(repeating: "a", count: RemoteScreenControlMessage.maxClipboard + 1)
        #expect(throws: RemoteScreenError.self) { try RemoteScreenControlMessage(data: RemoteScreenControlMessage.clipboard(tooBig).encoded()) }
    }

    @Test func controlMessagesFromTheWireAreCheckedAndClamped() throws {
        #expect(throws: RemoteScreenError.self) { try RemoteScreenControlMessage(data: Data(#"{"t":"nope"}"#.utf8)) }
        #expect(throws: RemoteScreenError.self) { try RemoteScreenControlMessage(data: Data("not json".utf8)) }
        #expect(throws: RemoteScreenError.self) { try RemoteScreenControlMessage(data: Data(#"{"t":"key","down":true}"#.utf8)) }
        let wild = try RemoteScreenControlMessage(data: Data(#"{"t":"button","b":"left","down":true,"x":7,"y":-2,"clicks":9}"#.utf8))
        #expect(wild == .button(.left, down: true, at: CGPoint(x: 1, y: 0), clicks: 3, modifiers: []))
        let long = String(repeating: "a", count: RemoteScreenControlMessage.maxText + 10)
        #expect(throws: RemoteScreenError.self) { try RemoteScreenControlMessage(data: RemoteScreenControlMessage.text(long).encoded()) }
    }

    @Test func pointerMessagesRoundTripAndClamp() throws {
        for message: RemoteScreenPointerMessage in [.move(CGPoint(x: 0.1, y: 0.9)), .scroll(dx: -3, dy: 120.5, at: CGPoint(x: 0.5, y: 0.5))] {
            #expect(try RemoteScreenPointerMessage(data: message.encoded()) == message)
        }
        #expect(try RemoteScreenPointerMessage(data: Data(#"{"t":"move","x":-1,"y":2}"#.utf8)) == .move(CGPoint(x: 0, y: 1)))
        #expect(throws: RemoteScreenError.self) { try RemoteScreenPointerMessage(data: Data(#"{"t":"move"}"#.utf8)) }
    }

    // MARK: - Geometry

    @Test func fitsTheScreenInsideTheViewKeepingItsShape() {
        // An ultrawide Mac in a portrait phone: bands above and below.
        let geometry = RemoteScreenGeometry(screenSize: CGSize(width: 3440, height: 1440), viewSize: CGSize(width: 390, height: 844))
        let content = geometry.contentRect
        #expect(Self.close(content.width, 390))
        #expect(Self.close(content.height, 390 * 1440 / 3440))
        #expect(Self.close(content.midY, 422))
        #expect(Self.close(geometry.normalized(CGPoint(x: 0, y: content.minY)), CGPoint(x: 0, y: 0)))
        #expect(Self.close(geometry.normalized(CGPoint(x: 390, y: content.maxY)), CGPoint(x: 1, y: 1)))
        // Outside the picture is clamped to its edge.
        #expect(Self.close(geometry.normalized(CGPoint(x: 100, y: 0)), CGPoint(x: 100.0 / 390, y: 0)))
        #expect(!geometry.contains(CGPoint(x: 100, y: 0)))
        #expect(Self.close(geometry.viewPoint(CGPoint(x: 0.5, y: 0.5)), CGPoint(x: 195, y: 422)))
    }

    @Test func zoomKeepsThePointUnderTheFingers() {
        var geometry = RemoteScreenGeometry(screenSize: CGSize(width: 1600, height: 1200), viewSize: CGSize(width: 800, height: 600))
        let anchor = CGPoint(x: 200, y: 150)
        let before = geometry.normalized(anchor)
        geometry.zoom(by: 2, around: anchor)
        #expect(Self.close(geometry.zoom, 2))
        #expect(Self.close(geometry.normalized(anchor), before))
        // Pan stops at the picture's edges.
        geometry.pan(by: CGSize(width: 10_000, height: 10_000))
        #expect(Self.close(geometry.contentRect.minX, 0))
        #expect(Self.close(geometry.contentRect.minY, 0))
        geometry.zoom(by: 0.1, around: anchor)
        #expect(Self.close(geometry.zoom, 1))
        #expect(geometry.contentRect == geometry.fitRect)
        geometry.zoom(by: 1_000, around: anchor)
        #expect(Self.close(geometry.zoom, RemoteScreenGeometry.maxZoom))
    }

    @Test func revealBringsAPointBackIntoView() {
        var geometry = RemoteScreenGeometry(screenSize: CGSize(width: 1600, height: 1200), viewSize: CGSize(width: 800, height: 600))
        geometry.zoom(by: 4, around: CGPoint(x: 0, y: 0))
        let target = CGPoint(x: 0.9, y: 0.9)
        #expect(!CGRect(origin: .zero, size: geometry.viewSize).contains(geometry.viewPoint(target)))
        geometry.reveal(target)
        #expect(CGRect(origin: .zero, size: geometry.viewSize).insetBy(dx: 1, dy: 1).contains(geometry.viewPoint(target)))
    }

    /// Manny, Dec 2026: with the keyboard up the picture stayed behind it. What's in the middle stays in the
    /// middle of what is left, as large as it was; also turning the phone. Not zoomed, it fits what is left.
    @Test(arguments: [CGSize(width: 956, height: 200), CGSize(width: 440, height: 380), CGSize(width: 956, height: 300)])
    func aSmallerAreaKeepsWhatWasInTheMiddle(_ smaller: CGSize) {
        var geometry = RemoteScreenGeometry(screenSize: CGSize(width: 1920, height: 1080), viewSize: CGSize(width: 956, height: 380))
        geometry.zoom(by: 4, around: CGPoint(x: 300, y: 200))
        let middle = geometry.normalized(CGPoint(x: 478, y: 190)), width = geometry.contentRect.width
        geometry.viewSize = smaller
        #expect(Self.close(geometry.normalized(CGPoint(x: smaller.width / 2, y: smaller.height / 2)), middle, 0.001))
        #expect(Self.close(geometry.contentRect.width, width, 0.001))
        geometry.viewSize = CGSize(width: 956, height: 380)
        #expect(Self.close(geometry.normalized(CGPoint(x: 478, y: 190)), middle, 0.001))
        #expect(Self.close(geometry.zoom, 4, 0.001))
        geometry.resetZoom()
        geometry.viewSize = smaller
        #expect(geometry.contentRect == geometry.fitRect)
    }

    // MARK: - Staying connected

    /// Manny, Dec 2026: to the chat and back without losing the Mac; half a minute without using it, and it goes.
    @Test func goingToTheChatAndBackKeepsItConnected() {
        var stay = RemoteScreenStay()
        stay.setVisible(true, at: 100)
        #expect(stay.disconnectsAt == nil)
        stay.setVisible(false, at: 200)
        #expect(stay.disconnectsAt == 230)
        // Writing in the chat is using it.
        stay.used(at: 225)
        #expect(stay.disconnectsAt == 255)
        stay.setVisible(true, at: 250)
        #expect(stay.disconnectsAt == nil)
        // Another app in front, whether it was in sight or not.
        stay.appLeft(at: 300)
        #expect(stay.disconnectsAt == 330)
        stay.appReturned(at: 310)
        #expect(stay.disconnectsAt == nil)
        stay.setVisible(false, at: 400)
        stay.appLeft(at: 420)
        #expect(stay.disconnectsAt == 430)
    }

    @Test func asksForFaceIDOnceWhileTheAppIsInYourHands() {
        var stay = RemoteScreenStay()
        #expect(stay.needsUnlock)
        stay.unlocked()
        stay.setVisible(true, at: 0)
        stay.setVisible(false, at: 10)
        // An hour in the chat: the same hands.
        stay.used(at: 3_600)
        #expect(!stay.needsUnlock)
        stay.appLeft(at: 3_700)
        stay.appReturned(at: 3_720)
        #expect(!stay.needsUnlock)
        stay.appLeft(at: 3_800)
        stay.appReturned(at: 3_831)
        #expect(stay.needsUnlock)
    }

    @Test func theHandleSharesTheWidthBetweenTheChatAndTheScreen() {
        #expect(RemoteScreenSplit.fits(700) && !RemoteScreenSplit.fits(600))
        #expect(Self.close(RemoteScreenSplit.screenWidth(share: 0.5, of: 1_000), 500))
        // Neither disappears.
        #expect(RemoteScreenSplit.screenWidth(share: 0.05, of: 1_000) == RemoteScreenSplit.minScreen)
        #expect(Self.close(RemoteScreenSplit.screenWidth(share: 1, of: 1_000), 1_000 - RemoteScreenSplit.handle - RemoteScreenSplit.minChat))
        // The same share after dragging, with the sidebar folded away.
        let share = RemoteScreenSplit.share(screenWidth: 600, of: 1_000)
        #expect(Self.close(RemoteScreenSplit.screenWidth(share: share, of: 1_300), 780))
        #expect(RemoteScreenSplit.share(screenWidth: -50, of: 1_000) == RemoteScreenSplit.share(screenWidth: RemoteScreenSplit.minScreen, of: 1_000))
    }

    @Test func mapsToTheMacsGlobalCoordinates() {
        let bounds = CGRect(x: -1512, y: 0, width: 1512, height: 982)
        #expect(RemoteScreenGeometry.displayPoint(CGPoint(x: 0, y: 0), in: bounds) == CGPoint(x: -1512, y: 0))
        #expect(RemoteScreenGeometry.displayPoint(CGPoint(x: 0.5, y: 0.5), in: bounds) == CGPoint(x: -756, y: 491))
        // The far edge stays on the screen (the last pixel, not the next display).
        #expect(RemoteScreenGeometry.displayPoint(CGPoint(x: 1, y: 1), in: bounds) == CGPoint(x: -1, y: 981))
    }

    // MARK: - Gestures

    private static func touchGeometry() -> RemoteScreenGeometry {
        RemoteScreenGeometry(screenSize: CGSize(width: 1600, height: 1200), viewSize: CGSize(width: 800, height: 600))
    }

    @Test func defaultModeFollowsTheDevice() {
        #expect(RemoteScreenInputMode.default(for: .pad) == .touch)
        #expect(RemoteScreenInputMode.default(for: .phone) == .trackpad)
        #expect(RemoteScreenInputMode.default(for: .mac) == .touch)
    }

    @Test func touchModeClicksWhereTapped() {
        var interpreter = RemoteScreenGestureInterpreter(mode: .touch)
        var geometry = Self.touchGeometry()
        func run(_ gesture: RemoteScreenGesture) -> [RemoteScreenPointerAction] { interpreter.handle(gesture, geometry: &geometry) }
        let point = CGPoint(x: 0.25, y: 0.5)
        #expect(run(.tap(at: CGPoint(x: 200, y: 300), time: 10)) == [
            .move(point), .button(.left, down: true, at: point, clicks: 1), .button(.left, down: false, at: point, clicks: 1),
        ])
        // A second tap right after, close by, is a double click.
        #expect(run(.tap(at: CGPoint(x: 204, y: 302), time: 10.2)).contains {
            if case .button(.left, true, _, 2) = $0 { true } else { false }
        })
        // Late or far away starts over.
        #expect(run(.tap(at: CGPoint(x: 600, y: 100), time: 10.3)).contains {
            if case .button(.left, true, _, 1) = $0 { true } else { false }
        })
        #expect(interpreter.cursor == CGPoint(x: 0.75, y: 1.0 / 6))
    }

    @Test func holdingIsARightClickAndHoldingAndMovingDrags() {
        var interpreter = RemoteScreenGestureInterpreter(mode: .touch)
        var geometry = Self.touchGeometry()
        func run(_ gesture: RemoteScreenGesture) -> [RemoteScreenPointerAction] { interpreter.handle(gesture, geometry: &geometry) }
        let start = CGPoint(x: 400, y: 300), center = CGPoint(x: 0.5, y: 0.5)
        #expect(run(.pressBegan(at: start)) == [.move(center)])
        #expect(run(.pressMoved(to: CGPoint(x: 403, y: 301))) == [])
        #expect(run(.pressEnded(at: CGPoint(x: 403, y: 301))) == [
            .button(.right, down: true, at: center, clicks: 1), .button(.right, down: false, at: center, clicks: 1),
        ])

        #expect(run(.pressBegan(at: start)) == [.move(center)])
        let moved = CGPoint(x: 0.6, y: 0.5)
        #expect(run(.pressMoved(to: CGPoint(x: 480, y: 300))) == [
            .button(.left, down: true, at: center, clicks: 1), .move(moved),
        ])
        #expect(run(.pressMoved(to: CGPoint(x: 560, y: 300))) == [.move(CGPoint(x: 0.7, y: 0.5))])
        #expect(run(.pressEnded(at: CGPoint(x: 560, y: 300))) == [
            .button(.left, down: false, at: CGPoint(x: 0.7, y: 0.5), clicks: 1),
        ])
    }

    @Test func twoFingersScrollInTheMacsPoints() {
        var interpreter = RemoteScreenGestureInterpreter(mode: .touch)
        var geometry = Self.touchGeometry()
        func run(_ gesture: RemoteScreenGesture) -> [RemoteScreenPointerAction] { interpreter.handle(gesture, geometry: &geometry) }
        // The picture is drawn at half size: 10 points of finger are 20 points on the Mac.
        #expect(run(.scroll(delta: CGSize(width: 0, height: -10), at: CGPoint(x: 400, y: 300))) == [
            .scroll(dx: 0, dy: -20, at: CGPoint(x: 0.5, y: 0.5)),
        ])
    }

    @Test func pinchZoomsLocallyAndOneFingerThenPans() {
        var interpreter = RemoteScreenGestureInterpreter(mode: .touch)
        var geometry = Self.touchGeometry()
        func run(_ gesture: RemoteScreenGesture) -> [RemoteScreenPointerAction] { interpreter.handle(gesture, geometry: &geometry) }
        // Not zoomed: one finger only moves the pointer (hover).
        #expect(run(.pan(delta: CGSize(width: 10, height: 0), at: CGPoint(x: 400, y: 300)))
            == [.move(CGPoint(x: 0.5, y: 0.5))])
        #expect(run(.pinch(scale: 2, at: CGPoint(x: 400, y: 300))) == [])
        #expect(Self.close(geometry.zoom, 2))
        let before = geometry.contentRect
        #expect(run(.pan(delta: CGSize(width: 50, height: 0), at: CGPoint(x: 400, y: 300))) == [])
        #expect(Self.close(geometry.contentRect.minX, before.minX + 50))
    }

    @Test func trackpadModeMovesThePointerRelatively() {
        var interpreter = RemoteScreenGestureInterpreter(mode: .trackpad)
        var geometry = Self.touchGeometry()
        func run(_ gesture: RemoteScreenGesture) -> [RemoteScreenPointerAction] { interpreter.handle(gesture, geometry: &geometry) }
        #expect(interpreter.cursor == CGPoint(x: 0.5, y: 0.5))
        // A finger anywhere moves the pointer by as much as it moves over the picture.
        #expect(run(.pan(delta: CGSize(width: 200, height: -150), at: CGPoint(x: 10, y: 10)))
            == [.move(CGPoint(x: 0.75, y: 0.25))])
        // Taps click where the pointer is, not where the finger is.
        #expect(run(.tap(at: CGPoint(x: 10, y: 10), time: 1)) == [
            .button(.left, down: true, at: CGPoint(x: 0.75, y: 0.25), clicks: 1),
            .button(.left, down: false, at: CGPoint(x: 0.75, y: 0.25), clicks: 1),
        ])
        #expect(run(.twoFingerTap(at: CGPoint(x: 10, y: 10))) == [
            .button(.right, down: true, at: CGPoint(x: 0.75, y: 0.25), clicks: 1),
            .button(.right, down: false, at: CGPoint(x: 0.75, y: 0.25), clicks: 1),
        ])
        // The pointer stays on the screen.
        _ = run(.pan(delta: CGSize(width: 10_000, height: 10_000), at: .zero))
        #expect(interpreter.cursor == CGPoint(x: 1, y: 1))
    }

    @Test func aMouseOrTrackpadOnTheIPadActsWhereItPoints() {
        var interpreter = RemoteScreenGestureInterpreter(mode: .trackpad)
        var geometry = Self.touchGeometry()
        func run(_ gesture: RemoteScreenGesture) -> [RemoteScreenPointerAction] { interpreter.handle(gesture, geometry: &geometry) }
        #expect(run(.hover(at: CGPoint(x: 200, y: 150))) == [.move(CGPoint(x: 0.25, y: 0.25))])
        #expect(run(.secondaryClick(at: CGPoint(x: 200, y: 150))) == [
            .button(.right, down: true, at: CGPoint(x: 0.25, y: 0.25), clicks: 1),
            .button(.right, down: false, at: CGPoint(x: 0.25, y: 0.25), clicks: 1),
        ])
        #expect(run(.dragBegan(at: CGPoint(x: 200, y: 150))) == [
            .move(CGPoint(x: 0.25, y: 0.25)), .button(.left, down: true, at: CGPoint(x: 0.25, y: 0.25), clicks: 1),
        ])
        #expect(run(.dragMoved(to: CGPoint(x: 400, y: 300))) == [.move(CGPoint(x: 0.5, y: 0.5))])
        #expect(run(.dragEnded(at: CGPoint(x: 400, y: 300))) == [
            .button(.left, down: false, at: CGPoint(x: 0.5, y: 0.5), clicks: 1),
        ])
    }

    // MARK: - Keyboard

    @Test func mapsHardwareKeysToMacKeyCodes() {
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0x04) == 0x00)  // a
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0x1D) == 0x06)  // z
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0x27) == 0x1D)  // 0
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0x28) == 0x24)  // return
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0x2A) == 0x33)  // delete
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0x33) == 0x29)  // ; (ñ on a Spanish layout)
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0x4F) == 0x7C)  // →
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0x3A) == 0x7A)  // F1
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0xE3) == 0x37)  // left ⌘
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0xE6) == 0x3D)  // right ⌥
        #expect(RemoteScreenKeymap.macKeyCode(hidUsage: 0x00) == nil)
        #expect(RemoteScreenKeymap.modifier(forKeyCode: 0x38) == .shift)
        #expect(RemoteScreenKeymap.modifier(forKeyCode: 0x00) == nil)
    }

    @Test func aTypedLetterWithToolbarModifiersBecomesItsKey() {
        // ⌘ held from the toolbar, then "c" on the touch keyboard: the Mac needs the key, not text.
        #expect(RemoteScreenKeymap.keyCode(forCharacter: "c") == RemoteScreenKeymap.Key.c)
        #expect(RemoteScreenKeymap.keyCode(forCharacter: "Q") == RemoteScreenKeymap.Key.q)
        #expect(RemoteScreenKeymap.keyCode(forCharacter: "1") == 0x12)
        #expect(RemoteScreenKeymap.keyCode(forCharacter: "0") == 0x1D)
        #expect(RemoteScreenKeymap.keyCode(forCharacter: " ") == RemoteScreenKeymap.Key.space)
        #expect(RemoteScreenKeymap.keyCode(forCharacter: "é") == nil)
    }

    @Test func splitsTypedTextIntoTextAndKeys() {
        #expect(RemoteScreenKeymap.typing("hola\nñ\tx") == [
            .text("hola"), .key(RemoteScreenKeymap.Key.returnKey), .text("ñ"), .key(RemoteScreenKeymap.Key.tab), .text("x"),
        ])
        #expect(RemoteScreenKeymap.typing("") == [])
    }

    @Test func toolbarShortcutsSendTheMacsKeys() {
        #expect(RemoteScreenKeymap.Shortcut.appSwitcher.key == RemoteScreenKeymap.Key.tab)
        #expect(RemoteScreenKeymap.Shortcut.appSwitcher.modifiers == .command)
        #expect(RemoteScreenKeymap.Shortcut.spotlight.key == RemoteScreenKeymap.Key.space)
        #expect(RemoteScreenKeymap.Shortcut.missionControl.modifiers == .control)
        #expect(RemoteScreenKeymap.Shortcut.lockScreen.modifiers == [.control, .command])
        #expect(RemoteScreenKeymap.Shortcut.paste.messages == [
            .key(code: 0x09, down: true, modifiers: .command), .key(code: 0x09, down: false, modifiers: .command),
        ])
    }

    @Test func toolbarModifiersApplyOnceOrStayLocked() {
        var sticky = RemoteScreenStickyModifiers()
        sticky.tap(.command)
        #expect(sticky.state(of: .command) == .once)
        let first = sticky.consume()
        #expect(first == .command)
        #expect(sticky.state(of: .command) == .off)
        sticky.tap(.shift)
        sticky.tap(.shift)
        #expect(sticky.state(of: .shift) == .locked)
        sticky.tap(.option)
        let both = sticky.consume()
        #expect(both == [.shift, .option])
        let lockedOnly = sticky.consume()
        #expect(lockedOnly == .shift)
        sticky.tap(.shift)
        #expect(sticky.active == [])
    }

    @Test func remembersWhatIsHeldToReleaseIt() {
        var pressed = RemoteScreenPressedInputs()
        let command = pressed.key(0x37, down: true)
        let a = pressed.key(0x00, down: true)
        let repeated = pressed.key(0x00, down: true)
        let left = pressed.button(.left, down: true)
        #expect(command && a && left)
        #expect(!repeated)  // the Mac already has it down
        #expect(pressed.heldButton == .left)
        let released = pressed.releaseAll()
        // Ordinary keys first, then modifiers, then buttons.
        #expect(released.keys == [0x00, 0x37])
        #expect(released.buttons == [.left])
        let again = pressed.releaseAll()
        #expect(again.keys.isEmpty)
        let stray = pressed.key(0x05, down: false)
        #expect(!stray)  // never pressed here: nothing to release
    }

    @Test func pointerMovesAreCoalescedToAHundredAndTwentyASecond() {
        var throttle = RemoteScreenPointerThrottle()
        func offer(_ message: RemoteScreenPointerMessage, _ time: TimeInterval) -> [RemoteScreenPointerMessage] { throttle.offer(message, at: time) }
        func flush(_ time: TimeInterval) -> [RemoteScreenPointerMessage] { throttle.flush(at: time) }
        #expect(offer(.move(CGPoint(x: 0.1, y: 0.1)), 1.000) == [.move(CGPoint(x: 0.1, y: 0.1))])
        #expect(offer(.move(CGPoint(x: 0.2, y: 0.2)), 1.002) == [])
        #expect(offer(.scroll(dx: 1, dy: 2, at: CGPoint(x: 0.2, y: 0.2)), 1.003) == [])
        #expect(offer(.scroll(dx: 1, dy: 3, at: CGPoint(x: 0.3, y: 0.3)), 1.004) == [])
        #expect(throttle.hasPending)
        #expect(flush(1.005) == [])
        #expect(flush(1.009) == [.move(CGPoint(x: 0.2, y: 0.2)), .scroll(dx: 2, dy: 5, at: CGPoint(x: 0.3, y: 0.3))])
        #expect(!throttle.hasPending)
        let rest = throttle.drain()
        #expect(rest == [])
    }

    // MARK: - The helper's credentials (read from the CLI's files, never printed)

    private static let machineKey = Data((0..<32).map { UInt8($0) })

    private static func settings(byAccount: Bool) -> Data {
        var object: [String: Any] = [
            "schemaVersion": 6,
            "activeServerId": "env_1",
            "servers": ["env_1": ["id": "env_1", "serverUrl": "https://happier.example.dev", "name": "Mine"]],
            "machineIdByServerId": ["env_1": "machine-plain"],
        ]
        if byAccount {
            object["machineIdByServerIdByAccountId"] = ["env_1": ["acct-1": "machine-acct"]]
            object["lastTokenSubByServerId"] = ["env_1": "acct-1"]
        }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private static func accessKey(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    @Test func readsTheActiveServerAndThisMachinesId() throws {
        let active = try RemoteScreenHostCredentials.activeServer(settings: Self.settings(byAccount: true))
        #expect(active.serverId == "env_1")
        #expect(active.serverURL.absoluteString == "https://happier.example.dev")
        #expect(active.machineId == "machine-acct")
        #expect(try RemoteScreenHostCredentials.activeServer(settings: Self.settings(byAccount: false)).machineId == "machine-plain")
        #expect(RemoteScreenHostCredentials.accessKeyPath(home: URL(fileURLWithPath: "/Users/x/.happier"), serverId: "env_1").path
            == "/Users/x/.happier/servers/env_1/access.key")
        #expect(throws: RemoteScreenHostCredentials.Failure.self) {
            try RemoteScreenHostCredentials.activeServer(settings: Data(#"{"activeServerId":"env_1"}"#.utf8))
        }
    }

    @Test func opensTheMachineKeyOfEitherVariant() throws {
        let token = "secret-token-value"
        let dataKey = try RemoteScreenHostCredentials(settings: Self.settings(byAccount: true), accessKey: Self.accessKey([
            "token": token, "encryption": ["publicKey": Data(repeating: 9, count: 32).base64EncodedString(),
                                          "machineKey": Self.machineKey.base64EncodedString()],
        ]))
        #expect(dataKey.token == token)
        #expect(dataKey.machineId == "machine-acct")
        let sealed = try ContentCipher.aesGCM(key: Self.machineKey).encryptBase64(["hello": "mac"])
        #expect(try dataKey.cipher.decryptBase64(sealed) == ["hello": "mac"])
        // Nothing secret in what the log prints.
        #expect(!String(describing: dataKey).contains(token))
        #expect(!String(describing: dataKey).contains(Self.machineKey.base64EncodedString()))

        let legacy = try RemoteScreenHostCredentials(settings: Self.settings(byAccount: false), accessKey: Self.accessKey([
            "token": token, "secret": Self.machineKey.base64EncodedString(),
        ]))
        if case .secretbox = legacy.cipher {} else { Issue.record("legacy credentials should use secretbox") }
    }

    @Test func aChangedKeyFormatFailsWithAClearMessage() {
        let settings = Self.settings(byAccount: true)
        for broken: [String: Any] in [
            ["token": "t"],
            ["token": "t", "encryption": ["machineKey": "not base64!"]],
            ["token": "t", "encryption": ["machineKey": Data(repeating: 1, count: 16).base64EncodedString()]],
            ["encryption": ["machineKey": Self.machineKey.base64EncodedString()]],
        ] {
            #expect {
                try RemoteScreenHostCredentials(settings: settings, accessKey: Self.accessKey(broken))
            } throws: { error in
                guard let failure = error as? RemoteScreenHostCredentials.Failure, case .accessKeyFormatChanged = failure else { return false }
                return String(describing: failure).contains("access.key") && !String(describing: failure).contains("not base64!")
            }
        }
    }

    // MARK: - What the helper tells the Mac app

    @Test func hostStatusRoundTripsAndGoesStale() throws {
        let now = Date(timeIntervalSince1970: 1_765_300_000)
        let status = RemoteScreenHostStatus(pid: 42, hostVersion: "1.0 (7)", updatedAt: now, permissions: .init(screen: true, accessibility: false),
                                            relay: .registered, viewer: "iPad", problem: nil, helperPath: "/Applications/Happier.app/Contents/Helpers/Happier Screen.app")
        let decoded = try RemoteScreenHostStatus.decode(status.encoded())
        #expect(decoded == status)
        #expect(decoded.isFresh(at: now.addingTimeInterval(RemoteScreenHostStatus.heartbeat)))
        #expect(!decoded.isFresh(at: now.addingTimeInterval(RemoteScreenHostStatus.heartbeat * 3)))
        #expect(RemoteScreenHostStatus.fileName == "host-status.json")
    }

    // MARK: - Turning the helper's LaunchAgent on and off

    /// launchd runs the agent with its label in `XPC_SERVICE_NAME`; a copy the app opens through
    /// Launch Services gets `application.<bundle id>.…` and only applies the app's request.
    @Test func onlyTheLaunchdInstanceServesTheScreen() {
        #expect(RemoteScreenAgent.isAgentInstance(xpcServiceName: "com.devmanny.happier.screenhost"))
        #expect(RemoteScreenAgent.isAgentInstance(xpcServiceName: "com.devmanny.happier.screenhost.manual"))
        #expect(!RemoteScreenAgent.isAgentInstance(xpcServiceName: "application.com.devmanny.happier.screenhost.5842.5843"))
        #expect(!RemoteScreenAgent.isAgentInstance(xpcServiceName: "com.devmanny.happier.screenhostile"))
        #expect(!RemoteScreenAgent.isAgentInstance(xpcServiceName: "0"))
        #expect(!RemoteScreenAgent.isAgentInstance(xpcServiceName: nil))
    }

    @Test func theHelperOnlyActsOnARequestTheAppJustMade() throws {
        let now = Date(timeIntervalSince1970: 1_765_300_000)
        let request = RemoteScreenAgent.Request(action: .enable, requestedAt: now)
        let decoded = try RemoteScreenAgent.decode(RemoteScreenAgent.Request.self, from: RemoteScreenAgent.encode(request))
        #expect(decoded == request)
        #expect(decoded.isFresh(at: now.addingTimeInterval(RemoteScreenAgent.requestMaxAge)))
        #expect(!decoded.isFresh(at: now.addingTimeInterval(RemoteScreenAgent.requestMaxAge + 1)))
    }

    @Test func theSwitchIsOnWhileLaunchdRunsTheHelperOrWaitsForApproval() throws {
        let answer = RemoteScreenAgent.State(status: .requiresApproval, answering: UUID(), problem: nil,
                                             updatedAt: Date(timeIntervalSince1970: 1_765_300_000))
        #expect(try RemoteScreenAgent.decode(RemoteScreenAgent.State.self, from: RemoteScreenAgent.encode(answer)) == answer)
        #expect(answer.isOn)
        #expect(RemoteScreenAgent.State(status: .enabled, answering: nil, problem: nil).isOn)
        #expect(!RemoteScreenAgent.State(status: .notRegistered, answering: nil, problem: nil).isOn)
        #expect(!RemoteScreenAgent.State(status: .notFound, answering: nil, problem: "Operation not permitted").isOn)
    }

    // MARK: - STUN and TURN, to reach the Mac from another network (Phase 3)

    @Test func theStatusCarriesTheServersToReachTheMacFromAnotherNetwork() throws {
        let servers = [
            RemoteScreenIceServer(urls: ["stun:turn.example.com:3478"]),
            RemoteScreenIceServer(urls: ["turn:turn.example.com:3478?transport=udp"], username: "1765386400:iPhone", credential: "c2lnbmVk"),
        ]
        let status = RemoteScreenStatus(hostVersion: "1.0 (9)", displays: [Self.display], permissions: .init(screen: true, accessibility: true),
                                        iceServers: servers)
        #expect(try RemoteScreenRPC.decodeResult(RemoteScreenStatus.self, from: RemoteScreenRPC.success(status)).iceServers == servers)
    }

    /// coturn's `use-auth-secret`: the username says when it expires and who it is for, and the
    /// password is that username's HMAC-SHA1 with the shared secret, in base64 (checked here
    /// against `openssl dgst -sha1 -hmac`).
    @Test func theMacSignsATurnUsernameThatExpiresInADay() throws {
        let config = try JSONDecoder().decode(RemoteScreenIceConfig.self, from: Data(#"""
        {"stun": ["stun:turn.example.com:3478"],
         "turn": {"urls": ["turn:turn.example.com:3478?transport=udp"], "secret": "north-remembers"}}
        """#.utf8))
        #expect(config.servers(label: "iPhone").map(\.isRelay) == [false, true])
        #expect(config.servers(label: "iPhone", now: Date(timeIntervalSince1970: 1_765_300_000)) == [
            RemoteScreenIceServer(urls: ["stun:turn.example.com:3478"]),
            RemoteScreenIceServer(urls: ["turn:turn.example.com:3478?transport=udp"], username: "1765386400:iPhone",
                                  credential: "TqBxOpcpMVmpOncTOpGNp3YaAVE="),
        ])
        // STUN alone: the devices find their own way, nothing to sign.
        let stunOnly = try JSONDecoder().decode(RemoteScreenIceConfig.self, from: Data(#"{"stun": ["stun:turn.example.com:3478"]}"#.utf8))
        #expect(stunOnly.servers(label: "iPhone") == [RemoteScreenIceServer(urls: ["stun:turn.example.com:3478"])])
        #expect(RemoteScreenIceConfig.path(home: URL(filePath: "/Users/me/.happier"), serverId: "env_1").path
            == "/Users/me/.happier/servers/env_1/screen-ice.json")
    }

    // MARK: - Whether macOS still vouches for the running helper

    #if os(macOS)
    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "\(tool) \(arguments.joined(separator: " "))")
    }

    /// A cleaner thinned the installed app's universal binaries while the helper ran (CleanMyMac,
    /// 13 Dec 2026): the process kept running, macOS stopped vouching for it and then dropped every
    /// click it posted. Here a universal program is started and thinned the same way.
    @Test func aProgramThinnedWhileItRunsIsNoLongerTrusted() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "happier-host-program-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "program.c")
        try Data("#include <unistd.h>\nint main(void) { sleep(60); return 0; }\n".utf8).write(to: source)
        let program = folder.appending(path: "program")
        try Self.run("/usr/bin/xcrun", ["clang", "-arch", "arm64", "-arch", "x86_64", "-o", program.path, source.path])

        let running = Process()
        running.executableURL = program
        try running.run()
        defer { running.terminate() }
        #expect(RemoteScreenHostProgram.isStillTrusted(pid: running.processIdentifier))

        // Only this Mac's architecture left, in a new file moved over the old one.
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let thin = folder.appending(path: "thin")
        try Self.run("/usr/bin/lipo", [program.path, "-thin", architecture, "-output", thin.path])
        try #require(rename(thin.path, program.path) == 0)
        #expect(!RemoteScreenHostProgram.isStillTrusted(pid: running.processIdentifier))
    }

    /// A wrong "no" about a healthy process would restart the helper on every heartbeat.
    @Test func aProcessRunningFromItsOwnFileIsTrusted() {
        #expect(RemoteScreenHostProgram.isStillTrusted())
    }
    #endif
}

/// Two fingers on the picture: they scroll or they zoom, never one after the other (Manny, Dec 2026:
/// dragging two fingers always opens or closes them a little, and that little zoomed instead).
struct RemoteScreenTwoFingersTests {
    private typealias Fingers = RemoteScreenTwoFingers

    private func fingers(_ steps: [(CGPoint, CGPoint)]) -> [Fingers.Intent] {
        var fingers = Fingers(CGPoint(x: 100, y: 300), CGPoint(x: 160, y: 300))
        return steps.map { fingers.moved(to: $0.0, $0.1) }
    }

    @Test func draggingBothScrollsThoughTheyOpenALittle() {
        #expect(fingers([(CGPoint(x: 100, y: 297), CGPoint(x: 160, y: 297)),
                         (CGPoint(x: 97, y: 286), CGPoint(x: 164, y: 288)),
                         // Far along, one finger lags behind: it's still the same scroll.
                         (CGPoint(x: 70, y: 200), CGPoint(x: 190, y: 160))]) == [.undecided, .scroll, .scroll])
    }

    @Test func openingThemZooms() {
        #expect(fingers([(CGPoint(x: 95, y: 300), CGPoint(x: 165, y: 300)),
                         (CGPoint(x: 85, y: 300), CGPoint(x: 178, y: 301)),
                         (CGPoint(x: 85, y: 200), CGPoint(x: 178, y: 201))]) == [.undecided, .zoom, .zoom])
        // With one finger still.
        #expect(fingers([(CGPoint(x: 100, y: 300), CGPoint(x: 190, y: 300))]) == [.zoom])
    }

    @Test func aDoubtIsNotLeftForLong() {
        #expect(fingers([(CGPoint(x: 80, y: 276), CGPoint(x: 180, y: 276)), (CGPoint(x: 70, y: 264), CGPoint(x: 190, y: 264))]) == [.undecided, .scroll])
    }
}

struct RemoteScreenScrollTargetTests {
    private let window = CGRect(x: 1000, y: 100, width: 600, height: 700)

    /// On an iPhone the pointer is wherever it was left: the window in use is the one that scrolls.
    @Test func scrollsTheWindowInUse() {
        #expect(RemoteScreenGeometry.scrollPoint(pointer: CGPoint(x: 50, y: 900), window: window) == CGPoint(x: 1300, y: 450))
        // With the pointer over it, the part of it that's under the pointer (a sidebar, a list).
        #expect(RemoteScreenGeometry.scrollPoint(pointer: CGPoint(x: 1050, y: 200), window: window) == CGPoint(x: 1050, y: 200))
        #expect(RemoteScreenGeometry.scrollPoint(pointer: CGPoint(x: 50, y: 900), window: nil) == CGPoint(x: 50, y: 900))
    }

    @Test func theTrackpadScrollsTheWindowInUseAndTouchTheOneUnderTheFingers() {
        func scroll(_ mode: RemoteScreenInputMode) -> [RemoteScreenPointerAction] {
            var geometry = RemoteScreenGeometry(screenSize: CGSize(width: 1600, height: 1200), viewSize: CGSize(width: 800, height: 600))
            var interpreter = RemoteScreenGestureInterpreter(mode: mode)
            return interpreter.handle(.scroll(delta: CGSize(width: 0, height: -10), at: CGPoint(x: 200, y: 300)), geometry: &geometry)
        }
        #expect(scroll(.trackpad) == [.scroll(dx: 0, dy: -20, at: CGPoint(x: 0.5, y: 0.5), inFocus: true)])
        #expect(scroll(.touch) == [.scroll(dx: 0, dy: -20, at: CGPoint(x: 0.25, y: 0.5), inFocus: false)])
    }

    @Test func theMacIsToldAndAnOlderAppIsUnderstood() throws {
        let message = RemoteScreenPointerMessage.scroll(dx: 0, dy: -4, at: CGPoint(x: 0.5, y: 0.5), inFocus: true)
        #expect(try RemoteScreenPointerMessage(data: message.encoded()) == message)
        #expect(try RemoteScreenPointerMessage(data: Data(#"{"t":"scroll","dx":0,"dy":-4,"x":0.5,"y":0.5}"#.utf8))
            == .scroll(dx: 0, dy: -4, at: CGPoint(x: 0.5, y: 0.5), inFocus: false))
        // What's added up while it waits keeps where it goes.
        var throttle = RemoteScreenPointerThrottle()
        _ = throttle.offer(.move(.zero), at: 1)
        _ = throttle.offer(message, at: 1.001)
        #expect(throttle.drain() == [message])
    }
}

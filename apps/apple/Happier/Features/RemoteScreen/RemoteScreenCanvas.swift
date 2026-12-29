import HappierKit
import HappierScreenKit
import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The Mac's picture and everything aimed at it: fingers, an iPad's trackpad or mouse, a hardware
/// keyboard, the touch keyboard (iOS); the Mac's own mouse and keyboard (macOS).
struct RemoteScreenCanvasView {
    let model: RemoteScreenModel
}

#if os(iOS)
extension RemoteScreenCanvasView: UIViewRepresentable {
    func makeUIView(context: Context) -> RemoteScreenCanvas {
        let canvas = RemoteScreenCanvas(model: model)
        model.attach(canvas.surface.renderer)
        return canvas
    }

    func updateUIView(_ canvas: RemoteScreenCanvas, context: Context) {
        canvas.surface.contentRect = model.geometry.contentRect
        canvas.showsKeyboard = model.keyboardShown
    }

    static func dismantleUIView(_ canvas: RemoteScreenCanvas, coordinator: ()) {
        canvas.model?.detach(canvas.surface.renderer)
    }
}

final class RemoteScreenCanvas: UIView, UIKeyInput, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    /// A held hardware key repeats like on the Mac (UIKit reports a press once).
    static let repeatDelay: TimeInterval = 0.45
    static let repeatInterval: TimeInterval = 1.0 / 25

    let surface = ScreenVideoSurface(frame: .zero)
    weak var model: RemoteScreenModel?
    /// An empty input view keeps the touch keyboard down while this stays first responder (so a
    /// hardware keyboard keeps working).
    private let noKeyboard = UIView(frame: .zero)
    private var pinch: UIPinchGestureRecognizer!
    private var twoFingerPan: UIPanGestureRecognizer!
    private var pan: UIPanGestureRecognizer!
    /// The two fingers on the picture, since the second one landed.
    private var twoFingers: RemoteScreenTwoFingers?
    private var repeating: (code: UInt16, timer: Timer)?

    var showsKeyboard = false {
        didSet {
            guard showsKeyboard != oldValue else { return }
            reloadInputViews()
            if !isFirstResponder { becomeFirstResponder() }
        }
    }

    init(model: RemoteScreenModel) {
        self.model = model
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        surface.isUserInteractionEnabled = false
        addSubview(surface)
        installGestures()
        addInteraction(UIPointerInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        surface.frame = bounds
        let size = bounds.size, scale = traitCollection.displayScale
        DispatchQueue.main.async { [weak self] in self?.model?.setViewSize(size, scale: scale) }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() } else { stopRepeating() }
    }

    // MARK: Touch keyboard

    override var canBecomeFirstResponder: Bool { true }
    /// Beside a conversation (iPad), keys go to whichever was touched last.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !isFirstResponder { becomeFirstResponder() }
        let fingers = event?.touches(for: self)?.filter { $0.type == .direct && $0.phase != .ended && $0.phase != .cancelled } ?? []
        twoFingers = fingers.count == 2 ? RemoteScreenTwoFingers(fingers[0].location(in: self), fingers[1].location(in: self)) : nil
        super.touchesBegan(touches, with: event)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { model?.keyboardShown = false }
        return resigned
    }

    override var inputView: UIView? { showsKeyboard ? nil : noKeyboard }

    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no

    func insertText(_ text: String) { model?.type(text) }
    func deleteBackward() { model?.press(RemoteScreenKeymap.Key.delete) }

    // MARK: Hardware keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key, let code = RemoteScreenKeymap.macKeyCode(hidUsage: key.keyCode.rawValue) else {
                unhandled.insert(press)
                continue
            }
            model?.key(code, down: true, modifiers: Self.modifiers(key.modifierFlags))
            if RemoteScreenKeymap.modifier(forKeyCode: code) == nil { startRepeating(code, modifiers: key.modifierFlags) }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        release(presses, with: event, cancelled: false)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        release(presses, with: event, cancelled: true)
    }

    private func release(_ presses: Set<UIPress>, with event: UIPressesEvent?, cancelled: Bool) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key, let code = RemoteScreenKeymap.macKeyCode(hidUsage: key.keyCode.rawValue) else {
                unhandled.insert(press)
                continue
            }
            if repeating?.code == code { stopRepeating() }
            model?.key(code, down: false, modifiers: Self.modifiers(key.modifierFlags))
        }
        guard !unhandled.isEmpty else { return }
        if cancelled { super.pressesCancelled(unhandled, with: event) } else { super.pressesEnded(unhandled, with: event) }
    }

    private func startRepeating(_ code: UInt16, modifiers: UIKeyModifierFlags) {
        stopRepeating()
        let flags = Self.modifiers(modifiers)
        let timer = Timer(timeInterval: Self.repeatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model?.key(code, down: true, modifiers: flags) }
        }
        timer.fireDate = Date(timeIntervalSinceNow: Self.repeatDelay)
        RunLoop.main.add(timer, forMode: .common)
        repeating = (code, timer)
    }

    private func stopRepeating() {
        repeating?.timer.invalidate()
        repeating = nil
    }

    static func modifiers(_ flags: UIKeyModifierFlags) -> RemoteScreenModifiers {
        var modifiers: RemoteScreenModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.alternate) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.alphaShift) { modifiers.insert(.capsLock) }
        return modifiers
    }

    // MARK: Gestures

    private func installGestures() {
        let direct = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        let pointer = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.allowedTouchTypes = direct + pointer
        tap.buttonMaskRequired = .primary
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(twoFingerTapped(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.allowedTouchTypes = direct
        let secondary = UITapGestureRecognizer(target: self, action: #selector(secondaryClicked(_:)))
        secondary.buttonMaskRequired = .secondary
        secondary.allowedTouchTypes = pointer
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.4
        press.allowableMovement = RemoteScreenGestureInterpreter.dragThreshold
        press.allowedTouchTypes = direct
        pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.allowedTouchTypes = direct
        pan.delegate = self
        twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.allowedTouchTypes = direct
        twoFingerPan.delegate = self
        // A trackpad's two-finger scroll or a mouse wheel (no touches at all).
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        // A mouse or trackpad button held and moved.
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.allowedTouchTypes = pointer
        pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.delegate = self
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        hover.delegate = self

        for recognizer in [tap, twoFingerTap, secondary, press, pan!, twoFingerPan, wheel, drag, pinch, hover] as [UIGestureRecognizer] {
            addGestureRecognizer(recognizer)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // The pointer's hover goes along with anything.
        if gestureRecognizer is UIHoverGestureRecognizer || other is UIHoverGestureRecognizer { return true }
        // Pinching and two-finger scrolling start alike (`RemoteScreenTwoFingers` tells them apart), and one
        // finger may already be moving when the second lands: it mustn't leave the other two without a say.
        let fingers: [UIGestureRecognizer] = [pinch, twoFingerPan, pan]
        return fingers.contains(gestureRecognizer) && fingers.contains(other)
    }

    /// What the two fingers are doing; nil for a gesture without fingers on the screen (an iPad's trackpad).
    private func intent(of recognizer: UIGestureRecognizer) -> RemoteScreenTwoFingers.Intent? {
        guard recognizer.numberOfTouches == 2 else { return twoFingers?.intent }
        return twoFingers?.moved(to: recognizer.location(ofTouch: 0, in: self), recognizer.location(ofTouch: 1, in: self))
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        model?.handle(.tap(at: recognizer.location(in: self), time: CACurrentMediaTime()))
    }

    @objc private func twoFingerTapped(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        model?.handle(.twoFingerTap(at: recognizer.location(in: self)))
    }

    @objc private func secondaryClicked(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        model?.handle(.secondaryClick(at: recognizer.location(in: self)))
    }

    @objc private func pressed(_ recognizer: UILongPressGestureRecognizer) {
        let point = recognizer.location(in: self)
        switch recognizer.state {
        case .began: model?.handle(.pressBegan(at: point))
        case .changed: model?.handle(.pressMoved(to: point))
        case .ended, .cancelled, .failed: model?.handle(.pressEnded(at: point))
        default: break
        }
    }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        let delta = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        model?.handle(.pan(delta: CGSize(width: delta.x, height: delta.y), at: recognizer.location(in: self)))
    }

    @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        if recognizer === twoFingerPan {
            switch intent(of: recognizer) {
            case .zoom: return recognizer.setTranslation(.zero, in: self)
            // What they move meanwhile isn't lost: it's still in the translation.
            case .undecided: return
            case .scroll, nil: break
            }
        }
        let delta = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        model?.handle(.scroll(delta: CGSize(width: delta.x, height: delta.y), at: recognizer.location(in: self)))
    }

    @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
        let point = recognizer.location(in: self)
        switch recognizer.state {
        case .began: model?.handle(.dragBegan(at: point))
        case .changed: model?.handle(.dragMoved(to: point))
        case .ended, .cancelled, .failed: model?.handle(.dragEnded(at: point))
        default: break
        }
    }

    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        switch intent(of: recognizer) {
        case .scroll:
            recognizer.scale = 1
            return
        case .undecided: return
        case .zoom, nil: break
        }
        model?.handle(.pinch(scale: recognizer.scale, at: recognizer.location(in: self)))
        recognizer.scale = 1
    }

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        model?.handle(.hover(at: recognizer.location(in: self)))
    }

    /// The Mac draws its own pointer in the picture; the iPad's would cover it.
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden()
    }
}

#else

extension RemoteScreenCanvasView: NSViewRepresentable {
    func makeNSView(context: Context) -> RemoteScreenCanvas {
        let canvas = RemoteScreenCanvas(model: model)
        model.attach(canvas.surface.renderer)
        return canvas
    }

    func updateNSView(_ canvas: RemoteScreenCanvas, context: Context) {
        canvas.surface.contentRect = model.geometry.contentRect
    }

    static func dismantleNSView(_ canvas: RemoteScreenCanvas, coordinator: ()) {
        canvas.model?.detach(canvas.surface.renderer)
    }
}

/// On a Mac, its own mouse and keyboard go straight through: positions, buttons, wheel and keys
/// as they happen. Key equivalents (⌘W, ⌘Q…) go to the other Mac too, while this view has focus.
final class RemoteScreenCanvas: NSView {
    let surface = ScreenVideoSurface(frame: .zero)
    weak var model: RemoteScreenModel?

    init(model: RemoteScreenModel) {
        self.model = model
        super.init(frame: .zero)
        surface.autoresizingMask = [.width, .height]
        addSubview(surface)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        surface.frame = bounds
        let size = bounds.size, scale = window?.backingScaleFactor ?? 2
        DispatchQueue.main.async { [weak self] in self?.model?.setViewSize(size, scale: scale) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        window?.acceptsMouseMovedEvents = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func mouseMoved(with event: NSEvent) { model?.pointer(at: point(event)) }
    override func mouseDragged(with event: NSEvent) { model?.pointer(at: point(event)) }
    override func rightMouseDragged(with event: NSEvent) { model?.pointer(at: point(event)) }
    override func otherMouseDragged(with event: NSEvent) { model?.pointer(at: point(event)) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        click(.left, down: true, event)
    }
    override func mouseUp(with event: NSEvent) { click(.left, down: false, event) }
    override func rightMouseDown(with event: NSEvent) { click(.right, down: true, event) }
    override func rightMouseUp(with event: NSEvent) { click(.right, down: false, event) }
    override func otherMouseDown(with event: NSEvent) { click(.middle, down: true, event) }
    override func otherMouseUp(with event: NSEvent) { click(.middle, down: false, event) }

    private func click(_ button: RemoteScreenMouseButton, down: Bool, _ event: NSEvent) {
        model?.button(button, down: down, at: point(event), clicks: max(event.clickCount, 1), modifiers: Self.modifiers(event.modifierFlags))
    }

    override func scrollWheel(with event: NSEvent) {
        // Lines (a wheel mouse) come out at about ten points each.
        let factor = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
        model?.scroll(dx: event.scrollingDeltaX * factor, dy: event.scrollingDeltaY * factor, at: point(event))
    }

    override func magnify(with event: NSEvent) {
        model?.zoom(by: 1 + event.magnification, around: point(event))
    }

    override func smartMagnify(with event: NSEvent) {
        model?.resetZoom()
    }

    override func keyDown(with event: NSEvent) {
        model?.key(event.keyCode, down: true, modifiers: Self.modifiers(event.modifierFlags))
    }

    override func keyUp(with event: NSEvent) {
        model?.key(event.keyCode, down: false, modifiers: Self.modifiers(event.modifierFlags))
    }

    /// ⌘-keys never reach `keyUp`, so they go down and up here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown, event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = Self.modifiers(event.modifierFlags)
        model?.key(event.keyCode, down: true, modifiers: modifiers)
        model?.key(event.keyCode, down: false, modifiers: modifiers)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        guard let modifier = RemoteScreenKeymap.modifier(forKeyCode: event.keyCode) else { return }
        let flags = Self.modifiers(event.modifierFlags)
        model?.key(event.keyCode, down: flags.contains(modifier), modifiers: flags)
    }

    static func modifiers(_ flags: NSEvent.ModifierFlags) -> RemoteScreenModifiers {
        var modifiers: RemoteScreenModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.capsLock) { modifiers.insert(.capsLock) }
        if flags.contains(.function) { modifiers.insert(.function) }
        return modifiers
    }
}
#endif

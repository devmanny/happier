#if os(iOS)
import HappierKit
import HappierScreenKit
import SwiftUI
import UIKit

/// The Mac being viewed on this iPhone or iPad, apart from the screen it was opened from: that one can go
/// (turning a large iPhone lays the whole app out again) and the Mac stays. It is over everything, beside
/// the conversation (iPad) or tucked into a small window in a corner while you're in the chat.
@MainActor
@Observable
final class RemoteScreenCenter {
    enum Place { case full, beside, corner }

    static let shared = RemoteScreenCenter()

    private(set) var model: RemoteScreenModel?
    private(set) var place = Place.full
    /// Which corner the small window is in, and where it is drawn (only there it takes touches).
    var corner = UnitPoint.topTrailing
    @ObservationIgnored var cornerFrame = CGRect.zero

    @ObservationIgnored private weak var scene: UIWindowScene?
    /// Windows with room for the Mac beside the conversation.
    private var roomy: Set<ObjectIdentifier> = []
    @ObservationIgnored private var overlay: RemoteScreenOverlayWindow?
    @ObservationIgnored private weak var windowBelow: UIWindow?
    @ObservationIgnored private var store: HappierStore?
    @ObservationIgnored private var stay = RemoteScreenStay()
    @ObservationIgnored private var resting: Task<Void, Never>?
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        // Writing in the chat is using the app, and the touch keyboard isn't in its windows.
        observers = [UITextView.textDidChangeNotification, UITextField.textDidChangeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.used() }
            }
        }
    }

    private static var now: TimeInterval { Date.now.timeIntervalSinceReferenceDate }

    // MARK: - Where it is

    func open(_ machineId: String, in scene: UIWindowScene?, store: HappierStore) {
        self.store = store
        if let scene, scene !== self.scene {
            removeOverlay()
            self.scene = scene
        }
        if model?.machineId != machineId {
            model?.close()
            model = RemoteScreenModel(machineId: machineId, machineName: String(localized: "Mac"))
        }
        show()
    }

    /// From the small window, or asked for again: large, and connected again if it had been left to rest.
    func show() {
        guard model != nil else { return }
        move(to: hasRoom ? .beside : .full)
        connect()
    }

    /// The whole screen, over the conversation.
    func fill() { move(to: .full) }

    /// To the conversation, without losing the Mac.
    func tuck() { move(to: place == .full && hasRoom ? .beside : .corner) }

    func close() {
        model?.close()
        model = nil
        resting?.cancel()
        move(to: .full)
    }

    func connect() {
        guard let model, let store, !model.isActive else { return }
        Task {
            await model.start(store: store, mustUnlock: stay.needsUnlock) { stay.unlocked() }
        }
    }

    /// Whether the Mac is beside the conversation in this window.
    func isBeside(in scene: UIWindowScene?) -> Bool { model != nil && place == .beside && scene != nil && scene === self.scene }

    /// The window has room for both, or no longer does (another app took part of the screen).
    func setRoom(_ hasRoom: Bool, in scene: UIWindowScene) {
        let id = ObjectIdentifier(scene)
        guard roomy.contains(id) != hasRoom else { return }
        if hasRoom { roomy.insert(id) } else { roomy.remove(id) }
        if !hasRoom, isBeside(in: scene) { move(to: .corner) }
    }

    /// Room beside the conversation in sight: with a sheet on top (Settings), it would be under it.
    var hasRoom: Bool {
        guard let scene, roomy.contains(ObjectIdentifier(scene)) else { return false }
        return mainWindow?.rootViewController?.presentedViewController == nil
    }

    private var mainWindow: UIWindow? {
        scene?.windows.first { !($0 is RemoteScreenOverlayWindow) && $0.windowLevel == .normal && !$0.isHidden }
    }

    private func move(to place: Place) {
        let changes = { self.place = place }
        if overlay != nil, model != nil { withAnimation(.snappy(duration: 0.3), changes) } else { changes() }
        if place == .corner { model?.keyboardShown = false }
        stay.setVisible(place != .corner && model != nil, at: Self.now)
        layOver()
        rest()
    }

    // MARK: - The window over the app

    private func layOver() {
        guard let scene, model != nil, place != .beside else { return removeOverlay() }
        let overlay = overlay ?? RemoteScreenOverlayWindow(windowScene: scene)
        self.overlay = overlay
        if place == .full {
            // What's typed goes to the Mac.
            if !overlay.isKeyWindow { windowBelow = scene.keyWindow }
            overlay.makeKeyAndVisible()
        } else {
            overlay.isHidden = false
            if overlay.isKeyWindow { (windowBelow ?? mainWindow)?.makeKey() }
        }
    }

    private func removeOverlay() {
        guard let overlay else { return }
        self.overlay = nil
        if overlay.isKeyWindow { (windowBelow ?? mainWindow)?.makeKey() }
        overlay.isHidden = true
        overlay.windowScene = nil
    }

    // MARK: - Resting

    /// A touch or a key anywhere in the app.
    func used() { stay.used(at: Self.now) }

    /// Disconnects once nobody has used it for a while (`RemoteScreenStay`), and keeps it at hand.
    private func rest() {
        resting?.cancel()
        guard model != nil, stay.disconnectsAt != nil else { return }
        resting = Task { [weak self] in
            while let self, let at = stay.disconnectsAt, !Task.isCancelled {
                let left = at - Self.now
                guard left > 0 else {
                    if model?.isActive == true { model?.close(.rested) }
                    endBackgroundTask()
                    return
                }
                try? await Task.sleep(for: .seconds(left))
            }
        }
    }

    /// Another app in front, or the phone locked: iOS lets it stay about as long as `RemoteScreenStay` does.
    func appEnteredBackground() {
        guard let model else { return }
        stay.appLeft(at: Self.now)
        if model.isActive, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "remote-screen") { [weak self] in
                MainActor.assumeIsolated {
                    self?.model?.close(.rested)
                    self?.endBackgroundTask()
                }
            }
        }
        rest()
    }

    func appBecameActive() {
        stay.appReturned(at: Self.now)
        endBackgroundTask()
        rest()
        guard let model, place != .corner else { return }
        switch model.phase {
        case .ended(.rested), .ended(.lost): connect()
        default: break
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

/// Over the app's own window: all of it while the Mac fills the screen, only the small window otherwise.
final class RemoteScreenOverlayWindow: UIWindow {
    override init(windowScene: UIWindowScene) {
        super.init(windowScene: windowScene)
        let host = UIHostingController(rootView: RemoteScreenOverlay().modifier(FollowsAppAppearance()))
        host.view.backgroundColor = .clear
        backgroundColor = .clear
        rootViewController = host
        windowLevel = .normal + 1
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let center = RemoteScreenCenter.shared
        guard center.place == .full || center.cornerFrame.contains(point) else { return nil }
        return super.hitTest(point, with: event)
    }
}

private struct RemoteScreenOverlay: View {
    private var center: RemoteScreenCenter { .shared }

    var body: some View {
        ZStack {
            if let model = center.model {
                switch center.place {
                case .full:
                    RemoteScreenView(model: model, isBeside: false)
                        .transition(.scale(scale: 0.3, anchor: center.corner).combined(with: .opacity))
                case .corner:
                    RemoteScreenCorner(model: model).transition(.opacity)
                case .beside:
                    EmptyView()
                }
            }
        }
    }
}

/// The Mac in a corner while you're in the chat: a touch brings it back, it moves to any corner, and the ✕
/// disconnects.
private struct RemoteScreenCorner: View {
    let model: RemoteScreenModel
    @State private var dragged = CGSize.zero
    private var center: RemoteScreenCenter { .shared }

    var body: some View {
        GeometryReader { proxy in
            let size = Self.size(in: proxy.size, screen: model.geometry.screenSize)
            window
                .frame(width: size.width, height: size.height)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }, action: { center.cornerFrame = $0.insetBy(dx: -8, dy: -8) })
                .offset(dragged)
                .gesture(DragGesture()
                    .onChanged { dragged = $0.translation }
                    .onEnded { drag in
                        AppHaptics.light()
                        let place = Self.place(center.corner, of: size, in: proxy.size)
                        let end = CGPoint(x: place.x + drag.predictedEndTranslation.width, y: place.y + drag.predictedEndTranslation.height)
                        withAnimation(.snappy(duration: 0.3)) {
                            center.corner = UnitPoint(x: end.x < proxy.size.width / 2 ? 0 : 1, y: end.y < proxy.size.height / 2 ? 0 : 1)
                            dragged = .zero
                        }
                    })
                .position(Self.place(center.corner, of: size, in: proxy.size))
        }
        // The keyboard is the chat's.
        .ignoresSafeArea(.keyboard)
    }

    private var window: some View {
        Button {
            AppHaptics.light()
            center.show()
        } label: {
            ZStack(alignment: .bottomLeading) {
                Color.black
                RemoteScreenThumbnail(model: model)
                if !isLive { Color.black.opacity(0.6) }
                Text(model.machineName)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(.black.opacity(0.6), in: .capsule)
                    .padding(6)
                state.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .foregroundStyle(.white)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .pointerHoverRow()
        .accessibilityLabel(Text("\(model.machineName)'s screen"))
        .accessibilityHint(Text("Goes back to it"))
        .overlay(alignment: .topTrailing) {
            Button {
                AppHaptics.light()
                center.close()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(.black.opacity(0.6), in: .circle)
                    .padding(6)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .pointerHover()
            .accessibilityLabel(Text("Disconnect"))
        }
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.25)) }
        .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
    }

    private var isLive: Bool { model.phase == .connected }

    @ViewBuilder private var state: some View {
        switch model.phase {
        case .connected: EmptyView()
        case .idle, .unlocking, .connecting, .interrupted: ProgressView().tint(.white)
        case .ended: Label("Reconnect", systemImage: "arrow.clockwise").font(.caption.weight(.semibold))
        }
    }

    static func size(in area: CGSize, screen: CGSize) -> CGSize {
        let shape = screen.height > 0 ? min(max(screen.width / screen.height, 1), 2.4) : 1.6
        let width = min(area.width * 0.42, 240)
        return CGSize(width: width, height: max(width / shape, 76))
    }

    /// Clear of the bars: the title's above, the composer below.
    static func place(_ corner: UnitPoint, of size: CGSize, in area: CGSize) -> CGPoint {
        let side = size.width / 2 + 12
        return CGPoint(x: corner.x == 0 ? side : area.width - side,
                       y: corner.y == 0 ? size.height / 2 + 56 : area.height - size.height / 2 - 120)
    }
}

/// The picture alone, whole, taking no touches.
private struct RemoteScreenThumbnail: UIViewRepresentable {
    let model: RemoteScreenModel

    func makeUIView(context: Context) -> Picture { Picture(model: model) }
    func updateUIView(_ view: Picture, context: Context) { view.shape = model.geometry.screenSize }
    static func dismantleUIView(_ view: Picture, coordinator: ()) { view.model?.detach(view.surface.renderer) }

    final class Picture: UIView {
        let surface = ScreenVideoSurface(frame: .zero)
        weak var model: RemoteScreenModel?
        var shape = CGSize.zero { didSet { if shape != oldValue { setNeedsLayout() } } }

        init(model: RemoteScreenModel) {
            self.model = model
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            addSubview(surface)
            model.attach(surface.renderer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func layoutSubviews() {
            super.layoutSubviews()
            surface.frame = bounds
            surface.contentRect = RemoteScreenGeometry(screenSize: shape, viewSize: bounds.size).fitRect
        }
    }
}

/// The conversation with the Mac beside it, in a window wide enough (iPad), and a handle to share the width.
/// The conversation is the same view with or without the Mac, so it keeps its place and what was being written.
struct RemoteScreenBeside<Conversation: View>: View {
    /// The sessions' sidebar, which is folded away when the three don't fit.
    @Binding var columns: NavigationSplitViewVisibility
    /// The whole window's width.
    let windowWidth: CGFloat
    let opened: () -> Void
    @ViewBuilder let conversation: Conversation
    @Environment(\.horizontalSizeClass) private var sizeClass
    @AppStorage("happier.remoteScreen.share") private var savedShare = 0.55
    /// While the handle is dragged.
    @State private var share: CGFloat?
    @State private var width: CGFloat = 0
    @State private var sessionsOpened = Date.distantPast
    @State private var scene: UIWindowScene?
    private var center: RemoteScreenCenter { .shared }
    private var hasRoom: Bool { sizeClass == .regular && RemoteScreenSplit.fits(windowWidth) }
    private var isBeside: Bool { center.isBeside(in: scene) }

    var body: some View {
        HStack(spacing: 0) {
            conversation.frame(maxWidth: .infinity, maxHeight: .infinity)
            if isBeside, let model = center.model {
                handle
                RemoteScreenView(model: model, isBeside: true)
                    .frame(width: RemoteScreenSplit.screenWidth(share: share ?? savedShare, of: width))
                    .transition(.move(edge: .trailing))
            }
        }
        .coordinateSpace(.named(Self.space))
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        .background(SceneReader(scene: $scene))
        .onChange(of: Room(scene: scene.map(ObjectIdentifier.init), fits: hasRoom), initial: true) { _, room in
            if let scene { center.setRoom(room.fits, in: scene) }
        }
        .onChange(of: isBeside) { _, isBeside in if isBeside { opened() } }
        .onChange(of: isBeside && !RemoteScreenSplit.fits(width)) { _, isTight in if isTight { makeRoom() } }
        .onChange(of: columns) { _, columns in if columns != .detailOnly { sessionsOpened = .now } }
    }

    private func makeRoom() {
        // The sessions, asked for just now where the three don't fit: the Mac waits in its corner.
        guard sessionsOpened.timeIntervalSinceNow < -2 else { return center.tuck() }
        withAnimation { columns = .detailOnly }
        Task {
            // Something else takes the room (the Tasks panel).
            try? await Task.sleep(for: .seconds(1))
            if isBeside, !RemoteScreenSplit.fits(width) { center.tuck() }
        }
    }

    private struct Room: Equatable {
        let scene: ObjectIdentifier?
        let fits: Bool
    }

    private static var space: String { "remote-screen-beside" }

    private var handle: some View {
        Capsule()
            .fill(share == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            .frame(width: 5, height: 48)
            .frame(width: RemoteScreenSplit.handle)
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .hoverEffect(.highlight)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space))
                .onChanged { share = RemoteScreenSplit.share(screenWidth: width - $0.location.x - RemoteScreenSplit.handle / 2, of: width) }
                .onEnded { _ in
                    if let share { savedShare = share }
                    share = nil
                })
            .accessibilityElement()
            .accessibilityLabel(Text("Screen width"))
            .accessibilityValue(Text(Double(share ?? savedShare), format: .percent.precision(.fractionLength(0))))
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 0.1 : -0.1
                savedShare = RemoteScreenSplit.share(screenWidth: (savedShare + step) * width, of: width)
            }
    }
}

/// The window's scene, for what is shown in it from outside its views.
struct SceneReader: UIViewRepresentable {
    @Binding var scene: UIWindowScene?

    func makeUIView(context: Context) -> Probe { Probe { scene = $0 } }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        private let found: (UIWindowScene?) -> Void

        init(found: @escaping (UIWindowScene?) -> Void) {
            self.found = found
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let scene = window?.windowScene else { return }
            DispatchQueue.main.async { [found] in found(scene) }
        }
    }
}
#endif

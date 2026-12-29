import HappierKit
import HappierScreenKit
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A Mac's screen, seen and controlled from here: the whole screen on iPhone and iPad or beside the
/// conversation on an iPad (`RemoteScreenCenter`), its own window on a Mac.
struct RemoteScreenView: View {
    let model: RemoteScreenModel
    #if os(iOS)
    /// Beside the conversation, under the window's bar.
    let isBeside: Bool
    @Environment(\.verticalSizeClass) private var heightClass
    /// On a phone on its side the keys only take room when asked for.
    @State private var showsKeys = false
    /// How much of this view the touch keyboard covers.
    @State private var covered: CGFloat = 0
    private var center: RemoteScreenCenter { .shared }
    private var isLow: Bool { heightClass == .compact }
    #else
    let tryAgain: () -> Void
    let close: () -> Void
    #endif

    private var isLive: Bool { model.phase == .connected || model.phase == .interrupted }

    var body: some View {
        ZStack {
            #if os(iOS)
            // Only what the bars and the keyboard leave free: the picture is centred and zoomed there.
            RemoteScreenCanvasView(model: model)
                .overlay { RemoteScreenPointerMarker(point: model.pointerMarker) }
                .opacity(isLive ? 1 : 0)
            RemoteScreenStatusOverlay(model: model, tryAgain: center.connect, close: center.close)
            #else
            Color.black.ignoresSafeArea()
            RemoteScreenCanvasView(model: model)
                .ignoresSafeArea(edges: .bottom)
                .opacity(isLive ? 1 : 0)
            RemoteScreenStatusOverlay(model: model, tryAgain: tryAgain, close: close)
            #endif
        }
        #if os(iOS)
        .safeAreaInset(edge: .top, spacing: 0) {
            // On its side with the keyboard up there's hardly any height left.
            if !(isLow && model.keyboardShown) {
                RemoteScreenTopBar(model: model, isBeside: isBeside, showsKeys: isLow && isLive && model.canControl ? $showsKeys : nil)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isLive, model.canControl, !isLow || showsKeys || model.keyboardShown {
                RemoteScreenKeyBar(model: model)
            }
        }
        .padding(.bottom, covered)
        .background { KeyboardCover(covered: $covered) }
        .background { Color.black.ignoresSafeArea(edges: isBeside ? .bottom : .all) }
        .ignoresSafeArea(.keyboard)
        .animation(.smooth(duration: 0.25), value: covered)
        .statusBarHidden(!isBeside)
        .persistentSystemOverlays(isBeside ? .automatic : .hidden)
        #else
        .toolbar { RemoteScreenMacToolbar(model: model, close: close) }
        .navigationTitle(model.machineName)
        .frame(minWidth: 480, minHeight: 320)
        #endif
    }
}

#if os(iOS)
/// Measures how much of the view behind it the touch keyboard covers. Not SwiftUI's own keyboard area: this
/// view types into the Mac, not into a field, and has to be sure of what is left. A floating or split
/// keyboard (iPad) covers nothing.
private struct KeyboardCover: UIViewRepresentable {
    @Binding var covered: CGFloat

    func makeUIView(context: Context) -> Probe { Probe { covered = $0 } }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        private let changed: (CGFloat) -> Void
        /// On the screen; nil while it's away.
        private var keyboard: CGRect?
        private var last: CGFloat = 0

        init(changed: @escaping (CGFloat) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            for name in [UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillChangeFrameNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(moved(_:)), name: name, object: nil)
            }
            NotificationCenter.default.addObserver(self, selector: #selector(left), name: UIResponder.keyboardWillHideNotification, object: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        @objc private func moved(_ note: Notification) {
            keyboard = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            measure()
        }

        @objc private func left() {
            keyboard = nil
            measure()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            measure()
        }

        private func measure() {
            var covered: CGFloat = 0
            if let keyboard, let window {
                let screen = window.screen.coordinateSpace.bounds, frame = convert(keyboard, from: window.screen.coordinateSpace)
                let isDocked = keyboard.maxY >= screen.maxY - 1 && keyboard.width >= screen.width - 1
                if isDocked, frame.intersects(bounds) { covered = bounds.maxY - frame.minY }
            }
            guard covered != last else { return }
            last = covered
            DispatchQueue.main.async { [changed] in changed(covered) }
        }
    }
}

/// This device's marker for the Mac's pointer (`RemoteScreenModel.pointerMarker`): a ring centred
/// on the point, so what is under the pointer stays visible.
private struct RemoteScreenPointerMarker: View {
    let point: CGPoint?

    var body: some View {
        if let point {
            Circle()
                .fill(.white.opacity(0.25))
                .strokeBorder(.white, lineWidth: 2)
                .frame(width: 20, height: 20)
                .shadow(color: .black.opacity(0.7), radius: 1.5)
                .position(point)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
#endif

/// Connecting, a dropped link, or why it ended and what to do about it.
private struct RemoteScreenStatusOverlay: View {
    let model: RemoteScreenModel
    let tryAgain: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            switch model.phase {
            case .idle, .unlocking:
                EmptyView()
            case .connecting:
                ProgressView()
                Text("Connecting to \(model.machineName)…").foregroundStyle(.white)
            case .interrupted:
                Spacer()
                Label("Reconnecting…", systemImage: "wifi.exclamationmark")
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
            case .connected:
                Spacer()
                if let toast = model.toast {
                    Text(toast)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .transition(.opacity)
                } else if !model.canControl {
                    Label("View only: on \(model.machineName), allow Happier Screen in Accessibility to control it.", systemImage: "eye")
                        .font(.footnote)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
            case .ended(let ending):
                ended(ending)
            }
        }
        .padding()
        .animation(.default, value: model.toast)
    }

    @ViewBuilder private func ended(_ ending: RemoteScreenModel.Ending) -> some View {
        let (title, detail, image) = Self.describe(ending, machine: model.machineName)
        ContentUnavailableView {
            Label(title, systemImage: image)
        } description: {
            Text(detail)
        } actions: {
            if ending != .closed {
                Button("Try Again", action: tryAgain).buttonStyle(.borderedProminent)
            }
            Button("Close", action: close)
        }
        .foregroundStyle(.white)
    }

    static func describe(_ ending: RemoteScreenModel.Ending, machine: String) -> (LocalizedStringKey, LocalizedStringKey, String) {
        switch ending {
        case .closed:
            ("Disconnected", "You closed the connection.", "display")
        case .rested:
            ("Resting", "It disconnected after a while without use.", "moon.zzz")
        case .displaced:
            ("Another Device Took Over", "Another device started viewing \(machine). One device at a time can view a Mac.", "rectangle.on.rectangle")
        case .unreachable(relay: false):
            ("Can't Reach \(machine) Directly", "The screen travels straight between your devices. Put both on the same network, or on Tailscale, and try again.", "network.slash")
        case .unreachable(relay: true):
            ("Can't Reach \(machine)", "Neither a direct connection nor the relay got through. Check the connection on both devices and try again.", "network.slash")
        case .lost:
            ("Connection Lost", "The connection to \(machine) dropped.", "wifi.slash")
        case .notServed:
            ("Screen Sharing Is Off on \(machine)", "On that Mac, open Happier → Settings → Remote Screen and turn on Allow Viewing This Mac.", "display.trianglebadge.exclamationmark")
        case .screenPermissionMissing:
            ("\(machine) Needs Screen Recording", "On that Mac, open Happier → Settings → Remote Screen and allow Happier Screen in Screen & System Audio Recording.", "rectangle.dashed.badge.record")
        case .refused(let message):
            ("\(machine) Refused", "\(message)", "xmark.octagon")
        case .locked:
            ("Locked", "Unlock to see \(machine)'s screen.", "lock")
        case .failed(let message):
            ("Couldn't Connect", "\(message)", "exclamationmark.triangle")
        }
    }
}

#if os(iOS)
/// Back to the chat, the Mac's name and link, the zoom, touch or trackpad, and the way out.
private struct RemoteScreenTopBar: View {
    @Bindable var model: RemoteScreenModel
    let isBeside: Bool
    /// Where the keys are shown on demand.
    let showsKeys: Binding<Bool>?
    private var center: RemoteScreenCenter { .shared }

    var body: some View {
        HStack(spacing: 14) {
            Button("Back to Chat", systemImage: isBeside ? "pip.enter" : "chevron.down") {
                AppHaptics.light()
                center.tuck()
            }
            .accessibilityHint(Text("Stays connected in a small window"))
            VStack(alignment: .leading, spacing: 0) {
                Text(model.machineName).font(.subheadline.weight(.semibold)).lineLimit(1)
                if let ms = model.roundTripMs {
                    Text("\(Int(ms.rounded())) ms").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if model.geometry.isZoomed {
                Button("Fit Screen", systemImage: "arrow.down.right.and.arrow.up.left") {
                    AppHaptics.light()
                    model.resetZoom()
                }
            }
            RemoteScreenSizeButton(model: model)
            if let showsKeys {
                Button("Keys", systemImage: "command") {
                    AppHaptics.light()
                    showsKeys.wrappedValue.toggle()
                }
                .foregroundStyle(showsKeys.wrappedValue ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                Button("Keyboard", systemImage: "keyboard") {
                    AppHaptics.light()
                    model.keyboardShown.toggle()
                }
            }
            Picker("Touch Mode", selection: $model.mode) {
                Label("Touch", systemImage: "hand.point.up.left").tag(RemoteScreenInputMode.touch)
                Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(RemoteScreenInputMode.trackpad)
            }
            .pickerStyle(.segmented)
            .fixedSize()
            if isBeside {
                Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                    AppHaptics.light()
                    center.fill()
                }
            }
            Button("Disconnect", systemImage: "xmark") {
                AppHaptics.light()
                center.close()
            }
        }
        .labelStyle(.iconOnly)
        .imageScale(.large)
        .foregroundStyle(.primary)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.bar, ignoresSafeAreaEdges: isBeside ? [] : .all)
    }
}

/// The keys a touch keyboard lacks: sticky ⌘ ⌥ ⌃ ⇧, Esc, Tab, arrows, the keyboard itself, paste
/// to the Mac, and the shortcuts iPadOS would take for itself.
private struct RemoteScreenKeyBar: View {
    let model: RemoteScreenModel

    private static let modifiers: [(RemoteScreenModifiers, String, LocalizedStringKey)] = [
        (.command, "⌘", "Command"), (.option, "⌥", "Option"), (.control, "⌃", "Control"), (.shift, "⇧", "Shift"),
    ]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button("Keyboard", systemImage: model.keyboardShown ? "keyboard.chevron.compact.down" : "keyboard") {
                    AppHaptics.light()
                    model.keyboardShown.toggle()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                Divider().frame(height: 24)
                ForEach(Self.modifiers, id: \.1) { modifier, symbol, name in
                    modifierKey(modifier, symbol: symbol, name: name)
                }
                Divider().frame(height: 24)
                key("esc", name: "Escape", RemoteScreenKeymap.Key.escape)
                key("⇥", name: "Tab", RemoteScreenKeymap.Key.tab)
                key("←", name: "Left Arrow", RemoteScreenKeymap.Key.left)
                key("↑", name: "Up Arrow", RemoteScreenKeymap.Key.up)
                key("↓", name: "Down Arrow", RemoteScreenKeymap.Key.down)
                key("→", name: "Right Arrow", RemoteScreenKeymap.Key.right)
                Divider().frame(height: 24)
                Button("Paste to Mac", systemImage: "doc.on.clipboard") {
                    AppHaptics.light()
                    if let text = UIPasteboard.general.string { model.paste(text) }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                RemoteScreenShortcutsMenu(model: model)
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(.bar)
    }

    private func modifierKey(_ modifier: RemoteScreenModifiers, symbol: String, name: LocalizedStringKey) -> some View {
        let state = model.sticky.state(of: modifier)
        return Button {
            AppHaptics.selection()
            model.tapModifier(modifier)
        } label: {
            Text(symbol)
                .font(.body.weight(state == .locked ? .bold : .regular))
                .frame(minWidth: 22)
                .underline(state == .locked)
        }
        .buttonStyle(.bordered)
        .tint(state == .off ? nil : .accentColor)
        .accessibilityLabel(Text(name))
        .accessibilityValue(state == .off ? Text("Off") : state == .once ? Text("Next key") : Text("Locked"))
    }

    private func key(_ title: String, name: LocalizedStringKey, _ code: UInt16) -> some View {
        Button {
            AppHaptics.light()
            model.press(code)
        } label: {
            Text(title).frame(minWidth: 22)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Text(name))
    }
}
#else
private struct RemoteScreenMacToolbar: ToolbarContent {
    let model: RemoteScreenModel
    let close: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .status) {
            if let ms = model.roundTripMs {
                Text("\(Int(ms.rounded())) ms").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if model.geometry.isZoomed {
                Button("Fit Screen", systemImage: "arrow.down.right.and.arrow.up.left") { model.resetZoom() }
            }
            RemoteScreenSizeButton(model: model)
            Button("Paste to Mac", systemImage: "doc.on.clipboard") {
                if let text = NSPasteboard.general.string(forType: .string) { model.paste(text) }
            }
            .disabled(!model.canControl)
            RemoteScreenShortcutsMenu(model: model)
            Button("Disconnect", systemImage: "xmark.circle", action: close)
        }
    }
}
#endif

/// The Mac's resolution while you watch: bigger letters, or more room. It gets its own back when you leave.
/// Not there for a Mac with one size, or with an older Happier Screen.
private struct RemoteScreenSizeButton: View {
    let model: RemoteScreenModel

    var body: some View {
        if let menu = model.sizeMenu, let display = model.display, model.canControl {
            let now = RemoteScreenSize(display)
            let own = display.original ?? now
            Menu {
                Section {
                    entry(own, "The Mac's Own", selected: display.original == nil) { model.resize(nil) }
                }
                if let suggested = menu.suggested {
                    Section {
                        entry(suggested, "Best for This Device", selected: now.isAsBig(as: suggested)) { model.resize(suggested) }
                    }
                }
                Section("More Sizes") {
                    ForEach(menu.others, id: \.self) { size in
                        entry(size, nil, selected: display.original != nil && now.isAsBig(as: size)) { model.resize(size) }
                    }
                }
            } label: {
                Label("Resolution", systemImage: "textformat.size")
            }
            .menuOrder(.fixed)
            .help(Text("Resolution"))
            .accessibilityValue(Text(verbatim: "\(now.width) × \(now.height)"))
        }
    }

    private func entry(_ size: RemoteScreenSize, _ title: LocalizedStringKey?, selected: Bool, choose: @escaping () -> Void) -> some View {
        Toggle(isOn: Binding(get: { selected }, set: { _ in
            AppHaptics.selection()
            choose()
        })) {
            if let title { Text(title) }
            Text(verbatim: "\(size.width) × \(size.height)")
        }
    }
}

/// Keys the system keeps for itself on this device.
private struct RemoteScreenShortcutsMenu: View {
    let model: RemoteScreenModel

    var body: some View {
        Menu {
            Button("App Switcher (⌘⇥)", systemImage: "square.stack") { send(.appSwitcher) }
            Button("Spotlight (⌘Space)", systemImage: "magnifyingglass") { send(.spotlight) }
            Button("Mission Control (⌃↑)", systemImage: "rectangle.3.group") { send(.missionControl) }
            Button("Lock Screen (⌃⌘Q)", systemImage: "lock") { send(.lockScreen) }
            Divider()
            Button("Paste (⌘V)", systemImage: "doc.on.clipboard") { send(.paste) }
            Button("Copy (⌘C)", systemImage: "doc.on.doc") { send(.copy) }
        } label: {
            Label("Shortcuts", systemImage: "command")
        }
        .labelStyle(.iconOnly)
        .disabled(!model.canControl)
    }

    private func send(_ shortcut: RemoteScreenKeymap.Shortcut) {
        AppHaptics.light()
        model.shortcut(shortcut)
    }
}

/// Opens a Mac's screen: a window of its own on a Mac, `RemoteScreenCenter` elsewhere.
struct RemoteScreenPresenter: ViewModifier {
    @Binding var machineId: String?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #else
    @Environment(HappierStore.self) private var store
    @State private var scene: UIWindowScene?
    #endif

    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .background(SceneReader(scene: $scene))
            #endif
            .onChange(of: machineId) { _, id in
                guard let id else { return }
                #if os(iOS)
                RemoteScreenCenter.shared.open(id, in: scene, store: store)
                #else
                openWindow(id: RemoteScreenWindow.id, value: id)
                #endif
                machineId = nil
            }
    }
}

extension View {
    func remoteScreen(machineId: Binding<String?>) -> some View {
        modifier(RemoteScreenPresenter(machineId: machineId))
    }
}

#if os(macOS)
/// One window per Mac being viewed.
struct RemoteScreenWindow: View {
    static let id = "remote-screen"
    @Binding var machineId: String?
    @Environment(HappierStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var model: RemoteScreenModel?

    var body: some View {
        Group {
            if let model {
                RemoteScreenView(model: model, tryAgain: { Task { await model.start(store: store) } }, close: {
                    model.close()
                    dismiss()
                })
            } else if machineId == nil {
                ContentUnavailableView("No Mac Selected", systemImage: "display")
            }
        }
        .task(id: machineId) {
            store.restore()
            guard let machineId, model?.machineId != machineId else { return }
            model?.close()
            let model = RemoteScreenModel(machineId: machineId, machineName: String(localized: "Mac"))
            self.model = model
            await model.start(store: store)
        }
        .onDisappear { model?.close() }
    }
}
#endif

extension Machine {
    /// Only a Mac runs Happier Screen.
    var canShareScreen: Bool { platform == "darwin" }
}

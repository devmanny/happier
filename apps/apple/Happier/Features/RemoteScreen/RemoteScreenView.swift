import HappierKit
import HappierScreenKit
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A Mac's screen, seen and controlled from here: full screen on iPhone and iPad, its own window
/// on a Mac.
struct RemoteScreenView: View {
    let machineId: String
    @Environment(HappierStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var model: RemoteScreenModel?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model {
                RemoteScreenCanvasView(model: model)
                    #if os(iOS)
                    .overlay { RemoteScreenPointerMarker(point: model.pointerMarker) }
                    #endif
                    .ignoresSafeArea(edges: .bottom)
                    .opacity(model.phase == .connected || model.phase == .interrupted ? 1 : 0)
                RemoteScreenStatusOverlay(model: model, tryAgain: { Task { await model.start(store: store) } }, close: close)
            }
        }
        #if os(iOS)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let model { RemoteScreenTopBar(model: model, close: close) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let model, model.phase == .connected || model.phase == .interrupted, model.canControl {
                RemoteScreenKeyBar(model: model)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        #else
        .toolbar {
            if let model { RemoteScreenMacToolbar(model: model, close: close) }
        }
        .navigationTitle(model?.machineName ?? String(localized: "Screen"))
        .frame(minWidth: 480, minHeight: 320)
        #endif
        .task {
            if model == nil {
                // Opened from a conversation before Machines loaded: read them for the Mac's name.
                if !store.machines.contains(where: { $0.id == machineId }) { await store.refreshMachines() }
                let name = store.machines.first { $0.id == machineId }?.name ?? String(localized: "Mac")
                model = RemoteScreenModel(machineId: machineId, machineName: name)
            }
            await model?.start(store: store)
        }
        .onDisappear { model?.close() }
    }

    private func close() {
        model?.close()
        dismiss()
    }
}

#if os(iOS)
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
/// Done, the Mac's name and link, touch or trackpad, and the zoom.
private struct RemoteScreenTopBar: View {
    @Bindable var model: RemoteScreenModel
    let close: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button("Done", systemImage: "xmark", action: close)
                .labelStyle(.iconOnly)
            VStack(alignment: .leading, spacing: 0) {
                Text(model.machineName).font(.subheadline.weight(.semibold)).lineLimit(1)
                if let ms = model.roundTripMs {
                    Text("\(Int(ms.rounded())) ms").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.geometry.isZoomed {
                Button("Fit Screen", systemImage: "arrow.down.right.and.arrow.up.left") {
                    AppHaptics.light()
                    model.resetZoom()
                }
                .labelStyle(.iconOnly)
            }
            Picker("Touch Mode", selection: $model.mode) {
                Label("Touch", systemImage: "hand.point.up.left").tag(RemoteScreenInputMode.touch)
                Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(RemoteScreenInputMode.trackpad)
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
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

/// Opens a Mac's screen: a window of its own on a Mac, full screen elsewhere.
struct RemoteScreenPresenter: ViewModifier {
    @Binding var machineId: String?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content.fullScreenCover(item: Binding(get: { machineId.map(RemoteScreenTarget.init) }, set: { machineId = $0?.id })) { target in
            RemoteScreenView(machineId: target.id)
        }
        #else
        content.onChange(of: machineId) { _, id in
            guard let id else { return }
            openWindow(id: RemoteScreenWindow.id, value: id)
            machineId = nil
        }
        #endif
    }
}

private struct RemoteScreenTarget: Identifiable {
    let id: String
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

    var body: some View {
        Group {
            if let machineId {
                RemoteScreenView(machineId: machineId)
            } else {
                ContentUnavailableView("No Mac Selected", systemImage: "display")
            }
        }
        .task { store.restore() }
    }
}
#endif

extension Machine {
    /// Only a Mac runs Happier Screen.
    var canShareScreen: Bool { platform == "darwin" }
}

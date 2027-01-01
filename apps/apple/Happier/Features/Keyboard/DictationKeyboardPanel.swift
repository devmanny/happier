#if os(iOS)
import HappierKit
import SwiftUI

/// Shown when the dictation keyboard opened the app. The app only opens to turn the microphone on
/// (a keyboard can't), so this says that and how to go back: the system's "◀ App" in the top-left
/// corner, which returns to the exact app you came from. Nothing here takes typing or dictation.
struct DictationKeyboardPanel: View {
    @Environment(DictationKeyboardService.self) private var keyboard
    @Environment(\.dismiss) private var dismiss

    /// On an iPad, Happier opens beside the app being typed in (or over it).
    private static var onPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: keyboard.microphoneOn ? "checkmark.circle.fill" : "mic.circle")
                        .font(.system(size: 52, weight: .regular))
                        .foregroundStyle(keyboard.microphoneOn ? Color.green : .secondary)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(height: 60)

                    Text(headline)
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)

                    if let error = keyboard.status.error {
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    } else {
                        Text(Self.onPad
                             ? "Happier opens this one time to turn on the microphone, because a keyboard can't do it by itself. Now go back to the window you were typing in, or tap ◀ in the top-left corner if you don’t see it: the keyboard starts listening as soon as you’re back."
                             : "Happier opens this one time to turn on the microphone, because a keyboard can't do it by itself. Now go back to the app you were typing in: the keyboard starts listening as soon as you’re back.")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // An iPad shows the other app's window beside Happier: there's no single way back to draw.
                    if !Self.onPad { BackHint() }

                    Text("The microphone stays on for 5 minutes after your last dictation, so you can keep dictating without coming back here.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    if keyboard.microphoneOn {
                        Button(role: .destructive) {
                            keyboard.turnOff()
                            dismiss()
                        } label: {
                            Text("Turn Off Microphone")
                        }
                        .buttonStyle(.borderless)
                        .pointerHover()
                        .font(.footnote)
                    }
                }
                .padding(24)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Dictation Keyboard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var headline: String {
        if keyboard.status.error != nil { return String(localized: "The microphone couldn't turn on") }
        return keyboard.microphoneOn
            ? String(localized: "The keyboard can listen now")
            : String(localized: "Turning on the microphone…")
    }
}

/// A sketch of the screen's top-left corner, pointing at the system's back button. It names no app:
/// the button shows whichever app you came from.
private struct BackHint: View {
    @State private var pulsing = false

    var body: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .topLeading) {
                UnevenRoundedRectangle(topLeadingRadius: 34, style: .continuous)
                    .strokeBorder(.secondary.opacity(0.5), lineWidth: 2)
                    .background(
                        UnevenRoundedRectangle(topLeadingRadius: 34, style: .continuous)
                            .fill(.quaternary.opacity(0.35))
                    )

                HStack(spacing: 2) {
                    Image(systemName: "arrowtriangle.left.fill").font(.system(size: 11))
                    Text("App name").font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background {
                    Capsule()
                        .stroke(Color.accentColor, lineWidth: 2)
                        .scaleEffect(pulsing ? 1.12 : 0.96)
                        .opacity(pulsing ? 0.15 : 0.9)
                }
                .padding(.top, 16)
                .padding(.leading, 22)

                Image(systemName: "hand.point.up.left.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.primary.opacity(0.75))
                    .offset(x: 92, y: 44)
            }
            .frame(width: 240, height: 110)
            .clipped()
            .accessibilityHidden(true)

            Text("Tap ◀ in the top-left corner")
                .font(.callout.weight(.medium))
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 1).repeatForever(autoreverses: true)) { pulsing = true }
        }
    }
}
#endif

#if os(iOS)
/// Puts the panel over Happier's window in front, in a window of its own. As a sheet of the main window
/// it didn't come out when that one already had a sheet up, or when another window was in front (a
/// conversation's own, the browser's).
@MainActor
final class DictationKeyboardPanelWindow {
    private var window: UIWindow?

    func show(_ keyboard: DictationKeyboardService) {
        guard window == nil, let scene = Self.sceneInFront else { return }
        remove()
        let host = UIHostingController(rootView: PanelHost(closed: { [weak self] in self?.remove() })
            .environment(keyboard)
            .modifier(FollowsAppAppearance()))
        host.view.backgroundColor = .clear
        let window = UIWindow(windowScene: scene)
        window.backgroundColor = .clear
        // Over the remote screen's too.
        window.windowLevel = .normal + 2
        window.rootViewController = host
        window.isHidden = false
        self.window = window
    }

    func remove() {
        window?.isHidden = true
        window?.windowScene = nil
        window = nil
    }

    private static var sceneInFront: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive && $0.session.role == .windowApplication }
        return scenes.first { $0.traitCollection.activeAppearance == .active } ?? scenes.first
    }
}

private struct PanelHost: View {
    let closed: () -> Void
    @Environment(DictationKeyboardService.self) private var keyboard

    var body: some View {
        @Bindable var keyboard = keyboard
        Color.clear.sheet(isPresented: $keyboard.showsPanel, onDismiss: closed) {
            DictationKeyboardPanel()
                .environment(keyboard)
                .presentationDetents([.large])
        }
    }
}
#endif

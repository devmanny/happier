import HappierKit
import SwiftUI
import UIKit

struct KeyboardView: View {
    let model: KeyboardModel

    var body: some View {
        // The width comes from UIKit's layout: a GeometryReader has no size of its own, and the
        // floating keyboard, which sizes itself, collapsed to it.
        keys(width: model.width)
    }

    /// The layout for a keyboard `width` points wide: the iPad's floating keyboard is about 320,
    /// narrower than a phone's, so the space bar and the side keys shrink to fit.
    private func keys(width: CGFloat) -> some View {
        let layout = Self.layout(width: width)
        return VStack(spacing: 6) {
            // One height whatever it says, nothing included: the keys mustn't move under the finger
            // when a take starts or as its words arrive.
            ZStack { Color.clear; caption }
                .frame(height: 36)
                .padding(.horizontal, 12)

            // The mic in the middle; Write on its left; delete over return on the right, centered on
            // the mic; space under the mic.
            Grid(horizontalSpacing: Self.spacing, verticalSpacing: 10) {
                GridRow {
                    VStack(spacing: 8) {
                        if model.needsGlobe, let controller = model.globeTarget {
                            GlobeKey(controller: controller).frame(height: 44)
                        }
                        if model.hasFullAccess {
                            WriteKey(listening: model.listeningToMessage,
                                     working: model.writing || (model.waiting && model.tapped == .message),
                                     action: model.messageTapped)
                                // As tall as delete and return together, or as one key under the globe.
                                .frame(height: model.needsGlobe ? 44 : 96)
                                .disabled(model.writing || (model.listening && !model.listeningToMessage))
                        }
                    }
                    .frame(width: layout.side)

                    if model.hasFullAccess {
                        MicButton(listening: model.listening && !model.listeningToMessage,
                                  waiting: model.waiting && model.tapped == nil, action: model.micTapped)
                            .disabled(model.writing || model.listeningToMessage)
                            .opacity(model.writing || model.listeningToMessage ? 0.35 : 1)
                    } else {
                        Text("Turn on Allow Full Access in Settings › General › Keyboard › Keyboards › Happier, so the keyboard can type what the app hears.")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 240)
                    }

                    VStack(spacing: 8) {
                        RepeatingKey(systemImage: "delete.left", accessibility: "Delete", action: model.deleteBackward)
                            .frame(height: 44)
                        Key(title: model.returnTitle, action: model.newline)
                            .frame(height: 44)
                    }
                    .frame(width: layout.side)
                }
                GridRow {
                    if model.microphoneOn, !model.listening, !model.writing {
                        Key(systemImage: "mic.slash", accessibility: "Turn off microphone", action: model.turnMicrophoneOff)
                            .frame(width: layout.side, height: 44)
                    } else {
                        Color.clear.frame(width: layout.side, height: 1)
                    }
                    SpaceKey(model: model)
                        .frame(width: layout.space, height: 44)
                    Color.clear.frame(width: layout.side, height: 1)
                }
            }
            .frame(maxWidth: .infinity)
            .opacity(model.trackpad ? 0.25 : 1)
            .animation(.easeOut(duration: 0.15), value: model.trackpad)
        }
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private static let spacing: CGFloat = 14
    private static let micWidth: CGFloat = 84

    /// The side columns (84 at most, never under 56) and the space bar (190 at most, at least as
    /// wide as the mic) for a keyboard `width` points wide, margins included.
    static func layout(width: CGFloat) -> (side: CGFloat, space: CGFloat) {
        let available = max(width - 16, 0) - 2 * spacing
        let side = min(84, max(56, (available - micWidth) / 2))
        let space = min(190, max(micWidth, available - 2 * side))
        return (side, space)
    }

    /// Only what needs saying: why the microphone can't start, or what the first tap does. The
    /// words being heard go straight into the text field (shown here too, they piled up and
    /// didn't follow deletes). A message's don't: here is where you see it's hearing you.
    @ViewBuilder private var caption: some View {
        let status = model.status
        if model.writing {
            Text("Writing your message…").font(.footnote).foregroundStyle(.secondary)
        } else if model.listeningToMessage {
            // About what fits on two lines.
            let heard = KeyboardTyping.latestWords(of: status?.text ?? "", limit: Int(model.width / 3.7))
            Text(heard.isEmpty ? String(localized: "Say what to tell them. Tap again and it's written for you.") : heard)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
        } else if let error = status?.error, !model.listening {
            Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.8)
        } else if model.hasFullAccess, !model.microphoneOn, !model.listening {
            Text("The first time, Happier opens to turn on the microphone. Come back with ◀ and it starts listening.")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
        }
    }
}

private struct MicButton: View {
    let listening: Bool
    let waiting: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(listening ? Color.red : Color.accentColor)
                    .frame(width: 84, height: 84)
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                if waiting {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: listening ? "stop.fill" : "mic.fill")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(.white)
                        .symbolEffect(.pulse, isActive: listening)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(listening ? Text("Stop dictating") : Text("Dictate"))
    }
}

/// Write: say what to tell someone ("tell him I'll be late") and the message is written for you.
private struct WriteKey: View {
    let listening: Bool
    let working: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            KeyFace(fill: listening ? .red : nil) {
                if working {
                    ProgressView()
                } else {
                    ViewThatFits(in: .vertical) {
                        VStack(spacing: 6) {
                            icon.font(.system(size: 24, weight: .medium))
                            title
                        }
                        HStack(spacing: 4) {
                            icon.font(.system(size: 15, weight: .medium))
                            title
                        }
                    }
                    .foregroundStyle(listening ? Color.white : isEnabled ? Color.accentColor : Color.secondary)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(listening ? Text("Write the message") : Text("Say what to write"))
    }

    private var icon: some View {
        Image(systemName: listening ? "stop.fill" : "wand.and.sparkles")
            .symbolEffect(.pulse, isActive: listening)
    }

    private var title: some View {
        Text(listening ? "Done" : "Write").font(.system(size: 14, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
    }
}

private struct Key: View {
    var title: String?
    var systemImage: String?
    var accessibility: LocalizedStringKey?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            KeyFace {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 18))
                } else if let title {
                    Text(title).font(.system(size: 16))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility.map { Text($0) } ?? Text(title ?? ""))
    }
}

/// Delete: once on tap, then repeating while held.
private struct RepeatingKey: View {
    let systemImage: String
    let accessibility: LocalizedStringKey
    let action: () -> Void
    @State private var repeating: Task<Void, Never>?

    var body: some View {
        KeyFace { Image(systemName: systemImage).font(.system(size: 18)) }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard repeating == nil else { return }
                    action()
                    repeating = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(450))
                        while !Task.isCancelled {
                            action()
                            try? await Task.sleep(for: .milliseconds(90))
                        }
                    }
                }
                .onEnded { _ in
                    repeating?.cancel()
                    repeating = nil
                })
            .accessibilityLabel(Text(accessibility))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

/// Space: a tap types a space; held, the keyboard becomes a trackpad and dragging moves the cursor,
/// sideways a character at a time and up or down a line at a time.
private struct SpaceKey: View {
    let model: KeyboardModel
    @State private var hold: Task<Void, Never>?
    @State private var touching = false
    /// Where the finger is, and where the cursor last moved from (in trackpad mode).
    @State private var finger: CGPoint = .zero
    @State private var anchor: CGPoint?

    private static let holdDelay: Duration = .milliseconds(350)
    private static let characterStep: CGFloat = 9
    private static let lineStep: CGFloat = 22

    var body: some View {
        KeyFace { Text("space").font(.system(size: 16)) }
            .opacity(model.trackpad ? 0 : 1)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    finger = value.location
                    if !touching {
                        touching = true
                        hold = Task { @MainActor in
                            try? await Task.sleep(for: Self.holdDelay)
                            guard !Task.isCancelled else { return }
                            anchor = finger
                            model.trackpadBegan()
                        }
                    }
                    if model.trackpad { follow() }
                }
                .onEnded { _ in
                    hold?.cancel()
                    hold = nil
                    if model.trackpad { model.trackpadEnded() } else { model.space() }
                    touching = false
                    anchor = nil
                })
            .accessibilityLabel(Text("space"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.space() }
    }

    private func follow() {
        guard var anchor else { return }
        let characters = Int((finger.x - anchor.x) / Self.characterStep)
        if characters != 0 {
            model.moveCursor(by: characters)
            anchor.x += CGFloat(characters) * Self.characterStep
        }
        // One line per event: the text around the cursor only catches up after each move.
        let lines = (finger.y - anchor.y) / Self.lineStep
        if lines <= -1 {
            model.moveLine(.up)
            anchor.y -= Self.lineStep
        } else if lines >= 1 {
            model.moveLine(.down)
            anchor.y += Self.lineStep
        }
        self.anchor = anchor
    }
}

private struct KeyFace<Content: View>: View {
    var fill: Color?
    @ViewBuilder let content: Content

    var body: some View {
        content
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(fill ?? Color(uiColor: .systemBackground).opacity(0.9), in: .rect(cornerRadius: 8))
            .shadow(color: .black.opacity(0.25), radius: 0, y: 1)
            .contentShape(.rect)
    }
}

/// The globe: a tap goes to the next keyboard, a hold lists them (the system's own handling, which
/// needs a UIKit control).
private struct GlobeKey: UIViewRepresentable {
    let controller: UIInputViewController

    func makeUIView(context: Context) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 18))
        configuration.baseForegroundColor = .label
        configuration.background.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.9)
        configuration.background.cornerRadius = 8
        let button = UIButton(configuration: configuration)
        button.accessibilityLabel = String(localized: "Next keyboard")
        button.addTarget(controller, action: #selector(UIInputViewController.handleInputModeList(from:with:)), for: .allTouchEvents)
        return button
    }

    func updateUIView(_ uiView: UIButton, context: Context) {}
}

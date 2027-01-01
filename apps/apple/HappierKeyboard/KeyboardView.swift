import HappierKit
import SwiftUI
import UIKit

/// Three low floors: a little screen (or, once there's text, quick changes to it), the main key, and
/// the keys you still need. The main key follows the text: dictate or ask the AI while there's none,
/// and only the AI once there is. Nothing here sends a message: that's the app's own key, or return.
struct KeyboardView: View {
    let model: KeyboardModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let top: CGFloat = 46
    private static let main: CGFloat = 44
    fileprivate static let low: CGFloat = 40
    private static let gap: CGFloat = 7
    private static let margin: CGFloat = 8
    /// The same in every state, so the app above never moves.
    static let height = margin + top + gap + main + gap + low + margin
    /// On a wide iPad the keys stay together, within reach, instead of stretching across it.
    private static let widest: CGFloat = 560

    private static let mainShape = RoundedRectangle(cornerRadius: 17, style: .continuous)

    var body: some View {
        VStack(spacing: Self.gap) {
            if model.face == .noAccess {
                SunkenScreen {
                    Text("Turn on Allow Full Access in Settings › General › Keyboard › Keyboards › Happier, so the keyboard can type what the app hears.")
                        .font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                        .minimumScaleFactor(0.8).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: Self.top + Self.gap + Self.main)
            } else {
                firstFloor.frame(maxHeight: Self.top)
                mainFloor.frame(maxHeight: Self.main)
            }
            lowFloor.frame(maxHeight: Self.low)
                .opacity(model.trackpad ? 0.25 : 1)
        }
        .padding(Self.margin)
        .frame(maxWidth: Self.widest)
        // Whatever room the system gives: the floors get lower in less of it, and never past it.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .clipped()
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .snappy(duration: 0.28), value: model.face)
        .animation(.easeOut(duration: 0.15), value: model.trackpad)
    }

    // MARK: The first floor

    @ViewBuilder private var firstFloor: some View {
        if let notice = model.notice {
            SunkenScreen {
                Text(notice).font(.system(size: 13, weight: .medium)).foregroundStyle(.red)
                    .lineLimit(2).minimumScaleFactor(0.8).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onTapGesture(perform: model.dismissNotice)
            .transition(.opacity)
        } else {
            switch model.face {
            case .noAccess:
                EmptyView()
            case .start:
                SunkenScreen {
                    HStack(spacing: 12) {
                        hint(model.microphoneOn ? "Tap and talk" : "Happier opens once to turn on the mic")
                        if model.microphoneOn { VoiceDots(mode: .still) }
                    }
                }
                .transition(.opacity)
            case .dictating:
                SunkenScreen { HeardVoice(model: model) }.transition(.opacity)
            case .asking:
                SunkenScreen { asked }.transition(.opacity)
            case .writing:
                SunkenScreen { VoiceDots(mode: .writing) }
                    .accessibilityElement()
                    .accessibilityLabel(Text("Writing your message"))
                    .transition(.opacity)
            case .dictated, .written:
                changes.transition(.opacity)
            }
        }
    }

    /// What the AI is being told: it doesn't go in the field, so here is where you see you're heard.
    private var asked: some View {
        VStack(spacing: 3) {
            let heard = model.status?.text ?? ""
            Text(heard.isEmpty ? String(localized: model.hasDraft ? "Say what to change" : "Say what to tell them") : heard)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(heard.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
            HeardVoice(model: model).frame(maxHeight: 19)
        }
    }

    private func hint(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
            .lineLimit(1).minimumScaleFactor(0.75).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Changes one tap away. Fix It, which makes a message of whatever was said, leads while the text is
    /// still as it was dictated.
    private var changes: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Self.gap) {
                change("Fix It", nil, leads: model.face == .dictated)
                change("Polish", Self.polish)
                change("Simpler", "Make it simpler")
                change("Shorter", "Make it shorter")
                change("In English", "Write it in English")
            }
            .frame(minWidth: min(model.width, Self.widest) - 2 * Self.margin)
            .frame(maxHeight: .infinity)
        }
        .scrollIndicators(.hidden)
        // To the keyboard's edges, so nothing is cut short of them.
        .contentMargins(.horizontal, Self.margin, for: .scrollContent)
        .padding(.horizontal, -Self.margin)
    }

    /// Only the mistakes: a message with every mark in its place, colons and semicolons included, reads
    /// as an AI's and not as theirs. In Spanish on purpose, and it works for a message in any language:
    /// asked the same in English, Sonnet now and then broke a Spanish one ("ni modo" came back "ni mod..").
    private static let polish = """
    Corrígelo sin reescribirlo: arregla la ortografía y los acentos, y pon las comas, los puntos y los signos de \
    pregunta o exclamación que le faltan. Deja mis palabras y su orden como están. Sin dos puntos, punto y coma ni \
    guiones, que se vea escrito en el teléfono. Déjalo en el idioma en que está
    """

    private func change(_ title: LocalizedStringKey, _ change: String?, leads: Bool = false) -> some View {
        Button { model.rewrite(change) } label: {
            Text(title)
                .font(.system(size: 14.5, weight: leads ? .semibold : .medium))
                .foregroundStyle(leads ? (scheme == .dark ? Color.black : .white) : .primary)
                .fixedSize()
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .frame(maxHeight: 38)
                .glassKey(Capsule(), leads ? .contrast : .plain)
        }
        .buttonStyle(KeyPress())
    }

    // MARK: The main floor

    @ViewBuilder private var mainFloor: some View {
        HStack(spacing: Self.gap) {
            switch model.face {
            case .noAccess:
                EmptyView()
            case .start:
                mainKey("Dictate", .accent, action: model.dictate) { symbol("mic.fill") }
                mainKey("AI", .plain, action: model.ask) { HappierMarkIcon() }
                    .accessibilityLabel(Text("Tell the AI what to write"))
            case .dictating, .asking:
                mainKey("Done", .accent, action: model.done) { symbol("checkmark", weight: .bold) }
            case .writing:
                HStack(spacing: 9) {
                    if model.returning { ProgressView().controlSize(.small) }
                    (model.returning ? Text("Writing it, then \(model.returnTitle ?? "")") : Text("Writing it your way"))
                        .font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .glassKey(Self.mainShape)
                    .opacity(0.65)
            case .dictated, .written:
                if model.canUndo {
                    Button(action: model.undo) {
                        symbol("arrow.uturn.backward").frame(width: 52).frame(maxHeight: .infinity).glassKey(Self.mainShape)
                    }
                    .buttonStyle(KeyPress())
                    .accessibilityLabel(Text("Undo"))
                }
                mainKey("Tell it what to change", .accent, action: model.ask) { symbol("mic.fill") }
            }
        }
        .transition(.opacity)
    }

    private func symbol(_ name: String, weight: Font.Weight = .medium) -> some View {
        Image(systemName: name).font(.system(size: 17, weight: weight))
    }

    private func mainKey(_ title: LocalizedStringKey, _ material: KeyMaterial, action: @escaping () -> Void,
                         @ViewBuilder icon: () -> some View) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                if model.waiting || model.returning { ProgressView().tint(material == .accent ? .white : nil).controlSize(.small) } else { icon() }
                Text(title).font(.system(size: 16.5, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(material == .accent ? Color.white : .primary)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassKey(Self.mainShape, material)
        }
        .buttonStyle(KeyPress())
        .disabled(model.waiting || model.returning)
    }

    // MARK: The low floor

    private var lowFloor: some View {
        HStack(spacing: Self.gap) {
            if model.needsGlobe, let controller = model.globeTarget {
                Color.clear.frame(width: 44).glassKey().overlay { GlobeKey(controller: controller) }
            }
            if model.microphoneOn, model.face != .dictating, model.face != .asking {
                roundKey("mic.slash", "Turn off microphone", action: model.turnMicrophoneOff)
            }
            SpaceKey(model: model)
            DeleteKey(model: model)
            Button(action: model.newline) {
                Group {
                    if let title = model.returnTitle {
                        Text(title).font(.system(size: 14.5, weight: .medium)).fixedSize().padding(.horizontal, 14)
                    } else {
                        Image(systemName: "return").font(.system(size: 16, weight: .medium)).frame(width: 44)
                    }
                }
                .opacity(model.returning ? 0 : 1)
                .overlay { if model.returning { ProgressView().controlSize(.small) } }
                .frame(maxHeight: .infinity)
                .glassKey()
            }
            .buttonStyle(KeyPress())
            .accessibilityLabel(Text(model.returnTitle ?? String(localized: "return")))
            .accessibilityValue(model.returning ? Text("Waiting for your words") : Text(verbatim: ""))
        }
    }

    private func roundKey(_ symbol: String, _ label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium)).frame(width: 44).frame(maxHeight: .infinity).glassKey()
        }
        .buttonStyle(KeyPress())
        .accessibilityLabel(Text(label))
    }
}

/// The voice in the dots. On its own, so only it is drawn again with each new level.
private struct HeardVoice: View {
    let model: KeyboardModel

    var body: some View { VoiceDots(mode: .voice(model.levels)) }
}

/// Delete: a letter on a tap; held, a word at a time, faster and faster.
private struct DeleteKey: View {
    let model: KeyboardModel
    @State private var holding: Task<Void, Never>?

    var body: some View {
        Image(systemName: "delete.left")
            .font(.system(size: 16, weight: .medium))
            .frame(width: 44)
            .frame(maxHeight: .infinity)
            .glassKey()
            .brightness(holding == nil ? 0 : 0.07)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard holding == nil else { return }
                    model.deleteBackward()
                    holding = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(350))
                        var pause = 170.0
                        while !Task.isCancelled, model.deleteWord() {
                            try? await Task.sleep(for: .milliseconds(Int(pause)))
                            pause = max(pause * 0.86, 45)
                        }
                    }
                }
                .onEnded { _ in
                    holding?.cancel()
                    holding = nil
                    model.deleteReleased()
                })
            .accessibilityLabel(Text("Delete"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.deleteBackward() }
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
        Text("space")
            .font(.system(size: 14.5, weight: .medium))
            .foregroundStyle(.primary.opacity(0.75))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassKey()
            .brightness(touching && !model.trackpad ? 0.07 : 0)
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

/// The globe: a tap goes to the next keyboard, a hold lists them (the system's own handling, which
/// needs a UIKit control).
private struct GlobeKey: UIViewRepresentable {
    let controller: UIInputViewController

    func makeUIView(context: Context) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "globe", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        configuration.baseForegroundColor = .label
        let button = UIButton(configuration: configuration)
        button.accessibilityLabel = String(localized: "Next keyboard")
        button.addTarget(controller, action: #selector(UIInputViewController.handleInputModeList(from:with:)), for: .allTouchEvents)
        return button
    }

    func updateUIView(_ uiView: UIButton, context: Context) {}
}

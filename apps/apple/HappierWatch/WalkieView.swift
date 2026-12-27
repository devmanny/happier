import HappierKit
import SwiftUI

/// One card per conversation: what the agent answered, listen to it, and hold to talk. The crown (or a
/// swipe) turns through them. Touching the text goes back through what was said; the name lists them all.
struct WalkieView: View {
    private enum Sheet: Identifiable {
        case conversations
        case history
        var id: Self { self }
    }

    @Environment(PhoneLink.self) private var phone
    @Environment(WatchCards.self) private var cards
    @Environment(WatchWalkie.self) private var walkie
    @Environment(WatchVoice.self) private var voice
    @Environment(\.scenePhase) private var scenePhase
    @State private var crown = 0.0
    @State private var sheet: Sheet?
    @FocusState private var crownFocused: Bool

    private struct Following: Equatable {
        let sessionId: String?
        let active: Bool
    }

    private var busy: Bool { walkie.isTalking || walkie.state == .starting }
    private var hasComputer: Bool { phone.walkie?.hasComputer == true }

    var body: some View {
        VStack(spacing: 5) {
            Group {
                if busy { TalkingPanel() } else if let card = cards.selected { self.card(card) } else { empty }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            StatusLine(hasComputer: hasComputer)
            TalkBar(enabled: hasComputer && cards.selected != nil)
        }
        .padding(.horizontal, 6)
        .focusable(!busy)
        .focused($crownFocused)
        .digitalCrownRotation($crown, from: 0, through: Double(max(cards.cards.count - 1, 1)),
                              by: 1, sensitivity: .low, isContinuous: false, isHapticFeedbackEnabled: true)
        .onChange(of: Int(crown.rounded())) { _, index in
            guard !busy, cards.cards.indices.contains(index) else { return }
            cards.select(cards.cards[index].sessionId)
        }
        .onChange(of: cards.index, initial: true) { _, index in
            if Int(crown.rounded()) != index { crown = Double(index) }
        }
        .onChange(of: phone.walkie) { _, _ in cards.contextChanged() }
        .onChange(of: sheet == nil, initial: true) { _, closed in if closed { crownFocused = true } }
        .task(id: Following(sessionId: cards.selectedId, active: scenePhase == .active)) {
            guard scenePhase == .active, let id = cards.selectedId else { return }
            await cards.follow(id)
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { EarButton() }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .conversations: ConversationList()
            case .history: HistoryView()
            }
        }
    }

    private func card(_ card: WalkieContext.Choice) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { sheet = .conversations } label: {
                HStack(spacing: 6) {
                    AgentBadge(agentId: card.agentId, size: 20)
                    Text(card.title).font(.headline).lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Lists the conversations")
            Button { sheet = .history } label: {
                Group {
                    if let main = cards.selectedWords?.main {
                        Text(SpokenText.from(markdown: main.text)).foregroundStyle(.primary.opacity(0.85))
                    } else if let problem = cards.problem {
                        Text(problem).foregroundStyle(.secondary)
                    } else if cards.selectedWords != nil {
                        Text("Nothing said here yet.").foregroundStyle(.secondary)
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                }
                .font(.caption)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(cards.selectedWords?.lines.isEmpty != false)
            .accessibilityHint("Shows the messages before it")
        }
        .id(card.sessionId)
        .transition(.opacity)
        .animation(.snappy(duration: 0.2), value: card.sessionId)
        // Along with the crown; short moves are taps.
        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { drag in
            guard abs(drag.translation.height) > abs(drag.translation.width) else { return }
            cards.step(drag.translation.height < 0 ? 1 : -1)
        })
    }

    private var empty: some View {
        ContentUnavailableView("Open Happier on your iPhone", systemImage: "iphone",
                               description: Text("Your conversations show up here."))
    }
}

/// While you talk: to whom, and for how long.
private struct TalkingPanel: View {
    @Environment(WatchCards.self) private var cards
    @Environment(WatchWalkie.self) private var walkie

    var body: some View {
        VStack(spacing: 6) {
            Text(cards.selected?.title ?? "").font(.footnote.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
            Image(systemName: "waveform")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.red)
                .symbolEffect(.variableColor.iterative, isActive: walkie.isTalking)
            if case .talking(let since) = walkie.state {
                Text(since, style: .timer).font(.title2.weight(.semibold)).monospacedDigit()
            } else {
                Text("Wait for the tap…").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One line: what's being sent, what the agent is doing, or what Oído is.
private struct StatusLine: View {
    let hasComputer: Bool
    @Environment(WatchCards.self) private var cards
    @Environment(WatchWalkie.self) private var walkie
    @Environment(WatchEar.self) private var ear

    var body: some View {
        content
            .font(.footnote)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: 14)
            .multilineTextAlignment(.center)
    }

    @ViewBuilder private var content: some View {
        switch walkie.state {
        case .sending: Text("Sending…").foregroundStyle(.secondary)
        case .sent: Label("Sent", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let message): Text(message).foregroundStyle(.red)
        case .starting, .talking: Text(walkie.button.isHandsFree ? "Tap to send" : "Let go to send").foregroundStyle(.secondary)
        case .idle:
            if !hasComputer {
                Text("Choose the computer in Settings › Oído on your iPhone.").foregroundStyle(.secondary)
            } else if case .failed(let message) = ear.state {
                Text(message).foregroundStyle(.red)
            } else if ear.state == .interrupted, cards.selectedWords?.lines.isEmpty != false {
                Text("Oído is paused").foregroundStyle(.orange)
            } else if cards.selectedWords?.working == true {
                Label("Working…", systemImage: "ellipsis").foregroundStyle(.secondary)
            } else if let later = cards.selectedWords?.laterThanMain, later > 0 {
                Text("+\(later) after this").foregroundStyle(.secondary)
            }
        }
    }
}

/// Listen, and talk: hold it, or tap it to talk hands-free until the next tap.
private struct TalkBar: View {
    let enabled: Bool
    @Environment(WatchCards.self) private var cards
    @Environment(WatchWalkie.self) private var walkie
    @Environment(WatchVoice.self) private var voice
    @GestureState private var holding = false

    private var speaking: Bool { voice.speakingId != nil }

    var body: some View {
        HStack(spacing: 8) {
            Button { left() } label: {
                Image(systemName: walkie.button.isHandsFree ? "trash.fill" : speaking ? "stop.fill" : "speaker.wave.2.fill")
                    .font(.body.weight(.semibold))
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(.fill.secondary))
            }
            .buttonStyle(.plain)
            .disabled(!walkie.button.isHandsFree && !speaking && cards.selectedWords?.main == nil)
            .accessibilityLabel(walkie.button.isHandsFree ? Text("Discard") : speaking ? Text("Stop") : Text("Listen"))
            talk
        }
    }

    private func left() {
        if walkie.button.isHandsFree {
            walkie.cancel()
        } else if speaking {
            voice.stop()
        } else if let words = cards.selectedWords, let main = words.main {
            voice.speak(main, in: words)
        }
    }

    private var talk: some View {
        Label(walkie.isTalking ? "Send" : "Talk", systemImage: walkie.isTalking ? "arrow.up" : "mic.fill")
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(Capsule().fill(walkie.isTalking ? Color.red : enabled ? Color.blue : Color.gray))
            .contentShape(Capsule())
            // `holding` also ends when the system takes the touch away, which `onEnded` doesn't report.
            .gesture(DragGesture(minimumDistance: 0).updating($holding) { _, held, _ in held = true })
            .onChange(of: holding) { _, held in
                guard enabled else { return }
                if held { walkie.press(for: cards.receiverForTalking()) } else { walkie.letGo() }
            }
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(walkie.isTalking ? Text("Send") : Text("Talk"))
            .accessibilityAction {
                if enabled { walkie.toggle(for: cards.receiverForTalking()) }
            }
    }
}

private struct ConversationList: View {
    @Environment(WatchCards.self) private var cards
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List(cards.cards) { choice in
            Button {
                cards.select(choice.sessionId)
                dismiss()
            } label: {
                HStack(spacing: 8) {
                    AgentBadge(agentId: choice.agentId, size: 24)
                    Text(choice.title).font(.footnote).lineLimit(2)
                    Spacer(minLength: 0)
                    if choice.sessionId == cards.selectedId { Image(systemName: "checkmark").foregroundStyle(.blue) }
                }
            }
        }
        .navigationTitle("Talk To")
    }
}

/// What was said lately, the newest at the bottom; touching a message reads it aloud.
private struct HistoryView: View {
    @Environment(WatchCards.self) private var cards
    @Environment(WatchVoice.self) private var voice

    var body: some View {
        @Bindable var cards = cards
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if let words = cards.selectedWords {
                    ForEach(words.lines) { line in row(line, in: words) }
                }
                Toggle("Read answers aloud", isOn: $cards.readsAnswers).font(.footnote).padding(.top, 6)
            }
            .padding(.horizontal, 4)
        }
        .defaultScrollAnchor(.bottom)
        .navigationTitle(cards.selected?.title ?? "")
    }

    private func row(_ line: WalkieWords.Line, in words: WalkieWords) -> some View {
        Button { voice.toggle(line, in: words) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(SpokenText.from(markdown: line.text)).font(.caption).multilineTextAlignment(.leading)
                if voice.speakingId == line.id {
                    Image(systemName: "speaker.wave.2.fill").font(.caption2).symbolEffect(.variableColor.iterative)
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(line.mine ? AnyShapeStyle(Color.blue.opacity(0.45)) : AnyShapeStyle(.fill.tertiary)))
            .frame(maxWidth: .infinity, alignment: line.mine ? .trailing : .leading)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Reads it aloud")
    }
}

/// Oído: a tap starts or stops listening (a meeting, say).
private struct EarButton: View {
    @Environment(WatchEar.self) private var ear

    var body: some View {
        Button { ear.toggle() } label: {
            Image(systemName: ear.isOn ? "ear.fill" : "ear")
                .foregroundStyle(ear.state == .listening ? Color.red : ear.isOn ? Color.orange : Color.primary)
                .symbolEffect(.pulse, isActive: ear.state == .listening)
        }
        .accessibilityLabel("Oído")
        .accessibilityValue(ear.isOn ? Text("Listening") : Text("Off"))
        .accessibilityHint(ear.isOn ? "Stops listening" : "Listens and sends what it hears to Oído through your iPhone")
    }
}

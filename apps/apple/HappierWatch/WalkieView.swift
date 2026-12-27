import HappierKit
import SwiftUI
import WatchKit

/// One card per conversation: what the agent answered, listen to it, and hold to talk. The crown (or a
/// swipe) turns through them. Touching the text goes back through what was said; the name lists them all.
struct WalkieView: View {
    private enum Sheet: Identifiable {
        case conversations
        case history
        case unsent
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

    private var busy: Bool { walkie.isBusy }
    private var hasComputer: Bool { phone.walkie?.hasComputer == true }

    var body: some View {
        VStack(spacing: 5) {
            Group {
                if busy { TalkingPanel() } else if let card = cards.selected { self.card(card) } else { empty }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if case .cancelled = walkie.state {
                Button { walkie.undoCancel() } label: {
                    Label("Deleted · Undo", systemImage: "arrow.uturn.backward")
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .background(Capsule().fill(.orange.opacity(0.35)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Sends what you said after all")
            } else if !busy, !walkie.stuck.isEmpty {
                Button { sheet = .unsent } label: {
                    Label("^[\(walkie.stuck.count) recording](inflect: true) not sent", systemImage: "exclamationmark.arrow.circlepath")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                StatusLine(hasComputer: hasComputer)
            }
            TalkBar(enabled: hasComputer && cards.selected != nil)
        }
        .padding(.horizontal, 6)
        // Impossible to miss: the whole screen says that letting go here deletes it.
        .background { if walkie.button.willCancel { Color.red.ignoresSafeArea() } }
        .animation(.easeOut(duration: 0.12), value: walkie.button.willCancel)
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
        // Also with the wrist down while it reads what arrives (`WatchVoice.isOn`).
        .task(id: Following(sessionId: cards.selectedId, active: scenePhase == .active || voice.isOn)) {
            guard scenePhase == .active || voice.isOn, let id = cards.selectedId else { return }
            await cards.follow(id)
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { EarButton() }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .conversations: ConversationList()
            case .history: HistoryView()
            case .unsent: UnsentView()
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
                    if let said = cards.saying[card.sessionId] {
                        // On its way: yours, before it's text.
                        MineBubble { Label { Text(Duration.seconds(said.seconds), format: .time(pattern: .minuteSecond)).monospacedDigit() } icon: { Image(systemName: "waveform") } }
                    } else if let words = cards.selectedWords, words.asked != nil || words.main != nil {
                        VStack(alignment: .leading, spacing: 5) {
                            if let asked = words.asked { MineBubble { Text(SpokenText.from(markdown: asked.text)).lineLimit(words.isAnswered ? 1 : 4) } }
                            if words.isAnswered, let main = words.main {
                                Text(SpokenText.from(markdown: main.text)).foregroundStyle(.primary.opacity(0.85))
                            }
                        }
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

/// Something of yours, as in the iPhone's conversation: blue and to the right.
private struct MineBubble<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.blue.opacity(0.55)))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 18)
    }
}

/// While you talk: to whom, and for how long.
private struct TalkingPanel: View {
    @Environment(WatchCards.self) private var cards
    @Environment(WatchWalkie.self) private var walkie

    var body: some View {
        if walkie.button.willCancel {
            VStack(spacing: 8) {
                Image(systemName: "trash.fill").font(.system(size: 58, weight: .bold))
                Text("Let go to delete").font(.headline)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            talking
        }
    }

    private var talking: some View {
        VStack(spacing: 6) {
            if walkie.button.isHandsFree {
                Text(cards.selected?.title ?? "").font(.footnote.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
            } else {
                // Where to slide to; it grows as the finger comes up.
                Label("Slide up to cancel", systemImage: "chevron.up")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(walkie.button.cancelProgress > 0.3 ? Color.white : Color.secondary)
                    .scaleEffect(1 + 0.25 * walkie.button.cancelProgress)
            }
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
        case .cancelled: EmptyView()
        case .starting, .talking:
            Text(walkie.button.willCancel ? "Come back down to send" : walkie.button.isHandsFree ? "Tap to send" : "Let go to send")
                .foregroundStyle(walkie.button.willCancel ? Color.white : Color.secondary)
        case .idle:
            if !hasComputer {
                Text("Choose the computer in Settings › Oído on your iPhone.").foregroundStyle(.secondary)
            } else if case .failed(let message) = ear.state {
                Text(message).foregroundStyle(.red)
            } else if ear.state == .interrupted, cards.selectedWords?.lines.isEmpty != false {
                Text("Oído is paused").foregroundStyle(.orange)
            } else if let id = cards.selectedId, cards.saying[id] != nil {
                Text("Turning it into text…").foregroundStyle(.secondary)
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
    /// The finger lifted; without it, the end of `holding` is the system taking the touch away.
    @State private var lifted = false
    /// The long press on the speaker, whose end is also a tap.
    @State private var toggledAt = Date.distantPast

    private var speaking: Bool { voice.speakingId != nil }

    var body: some View {
        HStack(spacing: 8) {
            Button { left() } label: {
                Image(systemName: walkie.button.isHandsFree ? "trash.fill" : speaking ? "stop.fill" : "speaker.wave.2.fill")
                    .font(.body.weight(.semibold))
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(.fill.secondary))
                    // Blue ring: what arrives is read by itself.
                    .overlay { if cards.readsAnswers, !walkie.isBusy { Circle().strokeBorder(.blue, lineWidth: 2) } }
            }
            .buttonStyle(.plain)
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.6).onEnded { _ in
                guard !walkie.isBusy else { return }
                cards.readsAnswers.toggle()
                if !cards.readsAnswers { voice.stop() }
                WKInterfaceDevice.current().play(cards.readsAnswers ? .success : .stop)
                toggledAt = .now
            })
            .disabled(!walkie.button.isHandsFree && !speaking && cards.selectedWords?.main == nil)
            .accessibilityLabel(walkie.button.isHandsFree ? Text("Discard") : speaking ? Text("Stop") : Text("Listen"))
            talk
        }
    }

    private func left() {
        // The end of the long press that just turned reading on or off.
        guard Date.now.timeIntervalSince(toggledAt) > 2 else { return }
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
            .background(Capsule().fill(walkie.button.willCancel ? Color.black.opacity(0.35) : walkie.isTalking ? Color.red : enabled ? Color.blue : Color.gray))
            .contentShape(Capsule())
            // `holding` also ends when the system takes the touch away (a notification on top), which
            // `onEnded` doesn't report: you're still talking.
            .gesture(DragGesture(minimumDistance: 0).updating($holding) { _, held, _ in held = true }
                .onChanged { walkie.moved(up: -$0.translation.height) }
                .onEnded { _ in lifted = true })
            .onChange(of: holding) { _, held in
                if held {
                    lifted = false
                    if enabled { walkie.press(for: cards.receiverForTalking()) }
                } else if lifted {
                    walkie.letGo()
                } else {
                    walkie.touchLost()
                }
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
                Toggle("Read what arrives", isOn: $cards.readsAnswers).font(.footnote).padding(.top, 6)
                Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")")
                    .font(.caption2).foregroundStyle(.tertiary)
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

/// What you said that isn't in its conversation: it's all here, to send again without saying it again.
private struct UnsentView: View {
    @Environment(WatchCards.self) private var cards
    @Environment(WatchWalkie.self) private var walkie

    var body: some View {
        List {
            ForEach(walkie.waiting) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(cards.cards.first { $0.sessionId == item.recording.sessionId }?.title ?? String(localized: "Conversation"))
                        .font(.footnote.weight(.semibold)).lineLimit(1)
                    Text(item.recording.startedAt, format: .dateTime.weekday().hour().minute()).font(.caption2).foregroundStyle(.secondary)
                    Text(item.isHeld ? "The app closed while you talked. What you said is saved." : item.handedOverAt == nil ? "Waiting for your iPhone" : "Not in the conversation yet")
                        .font(.caption2).foregroundStyle(.secondary)
                    HStack {
                        Button("Send") { walkie.sendAgain(item) }.tint(.blue)
                        Button("Delete", role: .destructive) { walkie.discard(item) }
                    }
                    .font(.footnote)
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 4)
            }
            if walkie.waiting.isEmpty { Label("All sent", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
        }
        .navigationTitle("Not Sent")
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

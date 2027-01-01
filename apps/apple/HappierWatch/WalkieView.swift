import HappierKit
import SwiftUI

/// One conversation: what the agent answered, listen to it, and hold to talk. The crown and the finger move
/// inside it. Its name, the glass button on top, is how to go to another: turning the crown used to change
/// it, and what was said went to the wrong one (Manny, Dec 2026).
struct WalkieView: View {
    private enum Sheet: Identifiable {
        case conversations
        case unsent
        var id: Self { self }
    }

    @Environment(PhoneLink.self) private var phone
    @Environment(WatchCards.self) private var cards
    @Environment(WatchWalkie.self) private var walkie
    @Environment(WatchVoice.self) private var voice
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isDimmed
    @State private var sheet: Sheet?

    private struct Following: Equatable {
        let sessionId: String?
        let active: Bool
    }

    private static let nameHeight = 34.0

    private var busy: Bool { walkie.isBusy }
    private var hasComputer: Bool { phone.walkie?.hasComputer == true }

    var body: some View {
        // Over something without a size of its own: what's here never pushes the button from under your finger.
        Color.clear.overlay(alignment: .topLeading) {
            Group {
                if busy { TalkingPanel() } else if let card = cards.selected { self.card(card) } else { empty }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 6)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottom }
        // The strip the system leaves free all around for the round corners is a good part of an Ultra's
        // screen (Manny, Dec 2026): the messages go to the edge, and the buttons follow the corners.
        .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
        // Impossible to miss: the whole screen says that letting go here deletes it.
        .background { if walkie.button.willCancel { Color.red.ignoresSafeArea() } }
        .animation(.easeOut(duration: 0.12), value: walkie.button.willCancel)
        .onChange(of: phone.walkie) { _, _ in cards.contextChanged() }
        .onChange(of: cards.asksWhom, initial: true) { _, asks in
            guard asks else { return }
            cards.asksWhom = false
            // It's what the button opens, not something that comes over the last conversation.
            var atOnce = Transaction()
            atOnce.disablesAnimations = true
            withTransaction(atOnce) { sheet = .conversations }
        }
        .onChange(of: isDimmed, initial: true) { _, dimmed in
            cards.isDimmed = dimmed
            voice.note(dimmed ? "dimmed" : "bright")
        }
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
            case .unsent: UnsentView()
            }
        }
    }

    /// What's going on, if anything is, and the buttons; the messages pass under them.
    private var bottom: some View {
        VStack(spacing: 4) {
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
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .background {
            if !busy {
                Color.black
                    .overlay(alignment: .top) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 10).offset(y: -10)
                    }
                    .allowsHitTesting(false)
            }
        }
    }

    private func card(_ card: WalkieContext.Choice) -> some View {
        ThreadView(sessionId: card.sessionId)
            // They fade as they go under the name: past it, a sliver of text would show below the time.
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: Self.nameHeight)
                    Color.black.ignoresSafeArea(.container, edges: .bottom)
                }
                .padding(.top, -Self.nameHeight)
                .padding(.horizontal, -6)
            }
            .safeAreaInset(edge: .top, spacing: 0) { name(card).padding(.bottom, 4) }
            .id(card.sessionId)
            .transition(.opacity)
            .animation(.snappy(duration: 0.2), value: card.sessionId)
    }

    /// Glass over the messages, which pass under it.
    private func name(_ card: WalkieContext.Choice) -> some View {
        Button { sheet = .conversations } label: {
            HStack(spacing: 6) {
                AgentBadge(agentId: card.agentId, size: 20)
                Text(card.title).font(.caption.weight(.semibold)).lineLimit(1)
                // Here and not above the buttons, where they'd take a line from the messages.
                if cards.selectedWords?.working == true {
                    Image(systemName: "ellipsis").foregroundStyle(.blue).symbolEffect(.variableColor.iterative, isActive: !isDimmed)
                        .accessibilityLabel("Working…")
                } else if let later = cards.selectedWords?.laterThanMain, later > 0 {
                    Text("+\(later)").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("+\(later) after this")
                }
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.leading, 7)
            .padding(.trailing, 11)
            .frame(height: Self.nameHeight)
            .contentShape(Capsule())
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Lists the conversations")
        .frame(maxWidth: .infinity, alignment: .leading)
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

/// One line, only when there's something to say: what's being sent, or what's wrong.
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
            .frame(maxWidth: .infinity)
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
            if cards.showsMuted {
                Label("The speaker is off", systemImage: "speaker.slash.fill").foregroundStyle(.orange)
            } else if !hasComputer {
                Text("Choose the computer in Settings › Oído on your iPhone.").foregroundStyle(.secondary)
            } else if case .failed(let message) = ear.state {
                Text(message).foregroundStyle(.red)
            } else if ear.state == .interrupted, cards.selectedWords?.lines.isEmpty != false {
                Text("Oído is paused").foregroundStyle(.orange)
            } else if let id = cards.selectedId, cards.saying[id] != nil {
                Text("Turning it into text…").foregroundStyle(.secondary)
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
    @Environment(\.isLuminanceReduced) private var isDimmed
    @GestureState private var holding = false
    /// The finger lifted; without it, the end of `holding` is the system taking the touch away.
    @State private var lifted = false

    private var speaking: Bool { voice.speakingId != nil }
    private var reads: Bool { cards.readsAnswers }

    var body: some View {
        HStack(spacing: 8) {
            Button { left() } label: {
                Image(systemName: walkie.button.isHandsFree ? "trash.fill" : reads ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.body.weight(.semibold))
                    // Nothing moves with the wrist down: an app that works too hard then is closed.
                    .symbolEffect(.variableColor.iterative, isActive: speaking && !isDimmed)
                    .foregroundStyle(reads || walkie.button.isHandsFree ? Color.primary : Color.secondary)
                    .frame(width: 50, height: 50)
                    .background(Circle().fill(.fill.secondary))
                    // Blue ring: it talks. Crossed out: it doesn't.
                    .overlay { if reads, !walkie.isBusy { Circle().strokeBorder(.blue, lineWidth: 2) } }
            }
            .buttonStyle(.plain)
            .disabled(walkie.isBusy && !walkie.button.isHandsFree)
            .accessibilityLabel(walkie.button.isHandsFree ? Text("Discard") : Text("Read aloud"))
            .accessibilityValue(walkie.button.isHandsFree ? Text("") : reads ? Text("On") : Text("Off"))
            talk
        }
    }

    private func left() {
        if walkie.button.isHandsFree { walkie.cancel() } else { cards.toggleReading() }
    }

    private var talk: some View {
        Label(walkie.isTalking ? "Send" : "Talk", systemImage: walkie.isTalking ? "arrow.up" : "mic.fill")
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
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
        List {
            NewConversationRow { dismiss() }
            let pinned = cards.cards.filter { $0.pinned == true }, others = cards.cards.filter { $0.pinned != true }
            if pinned.isEmpty || others.isEmpty {
                rows(cards.cards)
            } else {
                Section("Pinned") { rows(pinned) }
                Section("Recent") { rows(others) }
            }
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")")
                .font(.caption2).foregroundStyle(.tertiary).listRowBackground(Color.clear)
        }
        .navigationTitle("Talk To")
        .onAppear { cards.listAppeared() }
    }

    private func rows(_ choices: [WalkieContext.Choice]) -> some View {
        ForEach(choices) { choice in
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
    }
}

/// Say what to work on and a new conversation starts: taken out with the old home screen, back because
/// Manny missed it (Dec 2026).
private struct NewConversationRow: View {
    let started: () -> Void
    @Environment(WatchCards.self) private var cards
    @State private var starting = false
    @State private var problem: String?

    var body: some View {
        TextFieldLink(prompt: Text("What should we work on?")) {
            HStack(spacing: 8) {
                Image(systemName: "plus.bubble.fill").foregroundStyle(.blue).frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(starting ? "Starting…" : "New Session").font(.footnote.weight(.semibold))
                    if let problem { Text(problem).font(.caption2).foregroundStyle(.red) }
                }
                Spacer(minLength: 0)
                if starting { ProgressView().frame(width: 20, height: 20) }
            }
        } onSubmit: { text in
            let task = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty else { return }
            starting = true
            problem = nil
            Task {
                problem = await cards.startConversation(about: task)
                starting = false
                if problem == nil { started() }
            }
        }
        .disabled(starting)
    }
}

/// The conversation, for the crown and the finger: it opens where the last answer starts, and goes back up
/// through the older ones, loaded on the way.
private struct ThreadView: View {
    private static let sayingId = "saying"

    let sessionId: String
    @Environment(WatchCards.self) private var cards
    @Environment(WatchVoice.self) private var voice
    @Environment(\.isLuminanceReduced) private var isDimmed
    @State private var position = ScrollPosition(idType: String.self)
    /// The crown or the finger moved it: new messages don't take it away from there.
    @State private var isBrowsing = false
    @FocusState private var hasCrown: Bool
    /// Yours that are shown whole.
    @State private var opened: Set<String> = []

    private var saying: WatchCards.Saying? { cards.saying[sessionId] }
    private var anchor: String? { saying == nil ? cards.selectedWords?.anchorId : Self.sayingId }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                if cards.olderFrom != nil, !cards.thread.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .onAppear { Task { await cards.loadOlder() } }
                        // Still here after some came: there may be more.
                        .id(cards.olderFrom)
                }
                ForEach(cards.thread) { line in row(line).id(line.id) }
                if let saying {
                    // On its way: yours, before it's text.
                    MineBubble {
                        Label { Text(Duration.seconds(saying.seconds), format: .time(pattern: .minuteSecond)).monospacedDigit() } icon: { Image(systemName: "waveform") }
                    }
                    .id(Self.sayingId)
                }
                if cards.thread.isEmpty, saying == nil { nothing }
            }
            .scrollTargetLayout()
            .font(.caption)
        }
        .scrollPosition($position, anchor: .top)
        // Without a touch first: it's the only thing here for the crown to move.
        .focused($hasCrown)
        .onAppear { hasCrown = true }
        .onScrollPhaseChange { _, phase in if phase == .interacting { isBrowsing = true } }
        .onChange(of: anchor, initial: true) { _, anchor in
            // The crown needn't go through that phase; the position knows who moved it.
            guard let anchor, !(isBrowsing || position.isPositionedByUser) || anchor == Self.sayingId else { return }
            isBrowsing = false
            position.scrollTo(id: anchor, anchor: .top)
        }
    }

    @ViewBuilder private var nothing: some View {
        if let problem = cards.problem {
            Text(problem).foregroundStyle(.secondary)
        } else if cards.selectedWords != nil {
            Text("Nothing said here yet.").foregroundStyle(.secondary)
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func row(_ line: WalkieWords.Line) -> some View {
        if line.mine {
            // You know what you said: two lines, whole with a touch.
            Button { if opened.remove(line.id) == nil { opened.insert(line.id) } } label: {
                MineBubble { Text(SpokenText.from(markdown: line.text)).lineLimit(opened.contains(line.id) ? nil : 2) }
            }
            .buttonStyle(.plain)
        } else {
            HStack(alignment: .top, spacing: 4) {
                Text(SpokenText.from(markdown: line.text))
                    .foregroundStyle(voice.speakingId == line.id ? AnyShapeStyle(.white) : AnyShapeStyle(.primary.opacity(FYIMark.isOn(line.text) ? 0.5 : 0.85)))
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if voice.speakingId == line.id {
                    Image(systemName: "speaker.wave.2.fill").font(.caption2).foregroundStyle(.blue).symbolEffect(.variableColor.iterative, isActive: !isDimmed)
                }
            }
            .contentShape(Rectangle())
            // Not a button: one also counts the touch that ends a long press.
            .onTapGesture { cards.touched(line) }
            .onLongPressGesture { cards.held(line) }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Reads it aloud")
            .accessibilityAction { cards.touched(line) }
            .accessibilityAction(named: "Read from Here") { cards.held(line) }
        }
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

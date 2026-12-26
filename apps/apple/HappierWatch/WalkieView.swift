import HappierKit
import SwiftUI

/// On the home screen: who hears you, one tap from talking.
struct WalkieRow: View {
    let walkie: WalkieContext

    var body: some View {
        NavigationLink(value: WatchRoute.walkie) {
            HStack(spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.title3)
                    .foregroundStyle(walkie.target == nil ? Color.secondary : Color.blue)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Walkie-Talkie").font(.footnote.weight(.semibold))
                    Group {
                        if let target = walkie.target { Text(target.title) } else { Text("Choose who hears you") }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
        }
    }
}

/// Hold the button and talk; the crown turns through the conversations.
struct WalkieView: View {
    @Environment(PhoneLink.self) private var phone
    @Environment(WatchWalkie.self) private var walkie
    /// Where the crown is: an index of the choices, or -1 while nobody is chosen.
    @State private var crown = -1.0
    /// Shown while the crown turns; it becomes the receiver when it stops, or when you talk.
    @State private var picked: String?
    @State private var choosing = false
    @GestureState private var holding = false

    private var choices: [WalkieContext.Choice] { phone.walkie?.choices ?? [] }
    private var receiverId: String? { picked ?? phone.walkie?.target?.sessionId }
    private var receiver: WalkieContext.Choice? { choices.first { $0.sessionId == receiverId } }
    private var hasComputer: Bool { phone.walkie?.hasComputer == true }
    private var busy: Bool { walkie.isTalking || walkie.state == .starting }

    var body: some View {
        VStack(spacing: 6) {
            Button { choosing = true } label: {
                HStack(spacing: 6) {
                    if let receiver { AgentBadge(agentId: receiver.agentId, size: 22) }
                    Text(receiver?.title ?? String(localized: "Turn the crown to choose"))
                        .font(.footnote.weight(.semibold))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.plain)
            .disabled(busy || choices.isEmpty)
            .accessibilityHint("Chooses who hears you")
            talkButton
            status
                .font(.caption2)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 28)
        }
        .padding(.horizontal, 4)
        .focusable(!busy)
        .digitalCrownRotation($crown, from: phone.walkie?.target == nil ? -1 : 0, through: Double(max(choices.count - 1, 0)),
                              by: 1, sensitivity: .low, isContinuous: false, isHapticFeedbackEnabled: true)
        .onChange(of: Int(crown.rounded())) { _, index in
            guard !busy, choices.indices.contains(index), choices[index].sessionId != receiverId else { return }
            picked = choices[index].sessionId
        }
        // The crown stopped: that's the receiver, on every device.
        .task(id: picked) {
            guard picked != nil else { return }
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            aim()
        }
        .onChange(of: phone.walkie, initial: true) { _, _ in if picked == nil { placeCrown() } }
        .onDisappear {
            aim()
            walkie.cancel()
        }
        .sheet(isPresented: $choosing) { chooser }
        .navigationTitle("Walkie-Talkie")
    }

    private var talkButton: some View {
        Image(systemName: walkie.button.isHandsFree ? "arrow.up" : "mic.fill")
            .font(.system(size: 34, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Circle().fill(walkie.isTalking ? Color.red : receiver == nil || !hasComputer ? Color.gray : Color.blue))
            .scaleEffect(walkie.isTalking ? 1.06 : 1)
            .animation(.snappy(duration: 0.2), value: walkie.isTalking)
            .contentShape(Circle())
            // `holding` also ends when the system takes the touch away, which `onEnded` doesn't report.
            .gesture(DragGesture(minimumDistance: 0).updating($holding) { _, held, _ in held = true })
            .onChange(of: holding) { _, held in
                guard hasComputer else { return }
                if held {
                    aim()
                    walkie.press(for: receiverId)
                } else {
                    walkie.letGo()
                }
            }
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(walkie.isTalking ? Text("Send") : Text("Talk"))
            .accessibilityAction {
                guard hasComputer else { return }
                aim()
                walkie.toggle(for: receiverId)
            }
    }

    @ViewBuilder private var status: some View {
        if !hasComputer {
            Text("On your iPhone, choose the computer that transcribes in Settings › Oído.").foregroundStyle(.secondary)
        } else {
            switch walkie.state {
            case .idle: Text("Hold to talk, or tap to talk hands-free").foregroundStyle(.secondary)
            case .starting: Text("Wait for the tap…").foregroundStyle(.secondary)
            case .talking(let since):
                if walkie.button.isHandsFree {
                    HStack {
                        Text(since, style: .timer).monospacedDigit()
                        Button("Discard", role: .destructive) { walkie.cancel() }
                            .buttonStyle(.plain)
                            .foregroundStyle(.red)
                    }
                } else {
                    Text(since, style: .timer).monospacedDigit()
                }
            case .sending: Text("Sending to your iPhone…").foregroundStyle(.secondary)
            case .sent: Label("Sent", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed(let message): Text(message).foregroundStyle(.red)
            }
        }
    }

    private var chooser: some View {
        List(choices) { choice in
            Button {
                picked = choice.sessionId
                aim()
                choosing = false
            } label: {
                HStack(spacing: 8) {
                    AgentBadge(agentId: choice.agentId, size: 24)
                    Text(choice.title).font(.footnote).lineLimit(2)
                    Spacer(minLength: 0)
                    if choice.sessionId == receiverId { Image(systemName: "checkmark").foregroundStyle(.blue) }
                }
            }
        }
        .navigationTitle("Talk To")
    }

    private func aim() {
        if let picked { phone.aimWalkie(at: picked) }
        picked = nil
        placeCrown()
    }

    private func placeCrown() {
        let index = choices.firstIndex { $0.sessionId == phone.walkie?.targetId } ?? -1
        if Int(crown.rounded()) != index { crown = Double(index) }
    }
}

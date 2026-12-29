import HappierKit
import SwiftUI

/// The bell's inbox: a card each time a session waited on you, with the agent's last words and
/// what it wants (an approval, an answer, your reply), answered right on the card. A card stays,
/// with what you answered, until you swipe it away (`Inbox`); tapping it opens its session. Below,
/// the notifications of agent chats, which have no session.
struct InboxView: View {
    @Environment(NotificationInbox.self) private var notifications
    @Environment(HappierStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var inbox = Inbox.load()
    @State private var confirmingClear = false

    var body: some View {
        NavigationStack {
            List {
                if !inbox.pending.isEmpty {
                    Section("Waiting for You") {
                        ForEach(inbox.pending) { row($0) }
                    }
                }
                if !inbox.handled.isEmpty {
                    Section("Handled") {
                        ForEach(inbox.handled) { row($0) }
                    }
                }
                if !chatNotifications.isEmpty {
                    Section("Agent Chats") {
                        ForEach(chatNotifications) { notification in
                            Button { open(notification) } label: {
                                NotificationRow(notification: notification)
                            }
                            .buttonStyle(.pressable)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    withAnimation(.smooth) { notifications.remove(notification) }
                                }
                            }
                        }
                    }
                }
            }
            #if os(iOS)
            .listStyle(.plain)
            #endif
            .overlay {
                if inbox.cards.isEmpty && chatNotifications.isEmpty {
                    ContentUnavailableView("Nothing Waiting", systemImage: "tray",
                                           description: Text("When a session waits on you, it shows up here."))
                }
            }
            .refreshable {
                update()
                await notifications.refresh()
            }
            .navigationTitle("Inbox")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .sheetCloseButton()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Clear Handled") { confirmingClear = true }
                        .disabled(inbox.handled.isEmpty)
                }
            }
            .confirmationDialog("Remove every handled card?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Clear Handled", role: .destructive) {
                    withAnimation(.smooth) { inbox.removeHandled() }
                }
            }
        }
        .task { await notifications.refresh() }
        .onChange(of: store.sessionList, initial: true) { update() }
        .onChange(of: inbox) { _, inbox in inbox.save() }
    }

    private var chatNotifications: [DeliveredNotification] {
        notifications.notifications.filter { $0.sessionId == nil && $0.roomId != nil }
    }

    private func row(_ card: Inbox.Card) -> some View {
        InboxCardView(card: card, open: { open(card) },
                      decide: { allow in await decide(card, allow: allow) },
                      reply: { text in await reply(card, text) })
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                if !card.isPending {
                    Button("Remove", systemImage: "trash", role: .destructive) {
                        withAnimation(.smooth) { inbox.remove(card.id) }
                    }
                } else if card.wait == .reply {
                    // A pending card comes back while its session waits: read, it moves to Handled.
                    Button("Mark Read", systemImage: "envelope.open") {
                        Task { await store.setRead(card.sessionId, true) }
                    }
                    .tint(.blue)
                }
            }
            .contextMenu {
                Button("Open Session", systemImage: "arrow.up.forward") { open(card) }
                if !card.isPending {
                    Button("Remove", systemImage: "trash", role: .destructive) {
                        withAnimation(.smooth) { inbox.remove(card.id) }
                    }
                }
            }
            .task(id: card.id) {
                guard card.words == nil else { return }
                inbox.setWords(await store.lastAgentWords(card.sessionId) ?? "", for: card.id)
            }
    }

    private func update() {
        withAnimation(.smooth) { inbox.update(sessions: store.sessionList) }
    }

    private func open(_ card: Inbox.Card) {
        notifications.remove(shownIn: card.sessionId)
        dismiss()
        Task { await store.handle(card.openTap) }
    }

    private func open(_ notification: DeliveredNotification) {
        notifications.remove(notification)
        dismiss()
        Task { await store.handle(PushTap(sessionId: nil, roomId: notification.roomId, permission: nil)) }
    }

    private func decide(_ card: Inbox.Card, allow: Bool) async -> Bool {
        guard let tap = card.permissionTap(allow: allow), await store.handle(tap) else { return false }
        withAnimation(.smooth) { inbox.answer(card.id, with: allow ? .allowed : .denied) }
        notifications.remove(shownIn: card.sessionId)
        return true
    }

    private func reply(_ card: Inbox.Card, _ text: String) async -> Bool {
        guard await store.handle(card.replyTap(text)) else { return false }
        withAnimation(.smooth) { inbox.answer(card.id, with: .replied(text)) }
        notifications.remove(shownIn: card.sessionId)
        return true
    }
}

/// One card: the session, the agent's last words, what it waits for, and the way to answer it (or
/// how it was answered).
struct InboxCardView: View {
    let card: Inbox.Card
    let open: () -> Void
    let decide: (Bool) async -> Bool
    let reply: (String) async -> Bool
    @State private var draft = ""
    @State private var sending = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        AgentAvatar(agentId: card.agentId, size: 24)
                        Text(verbatim: card.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Text(ChatDate.messageLabel(card.since))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    // Empty once read: the agent said nothing, or it couldn't be read.
                    if card.words?.isEmpty != true {
                        Group {
                            if let words = card.words {
                                Text(verbatim: words)
                            } else {
                                Text(verbatim: "Reading what the agent said…").redacted(reason: .placeholder)
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if card.isPending || card.wait != .reply { waitLine }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerHoverRow(outset: 6)
            .accessibilityHint(Text("Opens the session"))

            if card.isPending {
                actions
                if failed {
                    Text("Couldn't reach the agent. Try again, or open the session.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } else {
                answerLine
            }
        }
        .padding(14)
        .background(Color.agentBubble.opacity(card.isPending ? 1 : 0.55),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder
    private var waitLine: some View {
        switch card.wait {
        case .permission(_, _, let summary):
            Label { Text("Asks permission: \(summary)") } icon: { Image(systemName: "hand.raised.fill").foregroundStyle(.orange) }
                .font(.footnote.weight(.medium))
                .lineLimit(2)
        case .question(_, _, let summary):
            Label { Text(verbatim: summary) } icon: { Image(systemName: "questionmark.bubble.fill").foregroundStyle(.blue) }
                .font(.footnote.weight(.medium))
                .lineLimit(3)
        case .reply:
            Label { Text("Finished · your turn") } icon: { Image(systemName: "text.bubble.fill").foregroundStyle(.green) }
                .font(.footnote.weight(.medium))
        }
    }

    @ViewBuilder
    private var actions: some View {
        switch card.wait {
        case .permission:
            HStack(spacing: 10) {
                Button { act { await decide(true) } } label: {
                    Text("Allow").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button(role: .destructive) { act { await decide(false) } } label: {
                    Text("Deny").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .disabled(sending)
        case .question:
            Button(action: open) {
                Label("Answer in the Session", systemImage: "arrow.up.forward").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        case .reply:
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Reply…", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.background, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                Button {
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    act {
                        let sent = await reply(text)
                        if sent { draft = "" }
                        return sent
                    }
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .buttonStyle(.plain)
                .pointerHover()
                .foregroundStyle(Color.userBubble)
                .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel(Text("Send"))
            }
        }
    }

    @ViewBuilder
    private var answerLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            switch card.answer {
            case .allowed:
                Label("You allowed it", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .denied:
                Label("You denied it", systemImage: "xmark.circle.fill").foregroundStyle(.red)
            case .replied(let text):
                Label { Text("You replied: \(text)").lineLimit(2) } icon: { Image(systemName: "arrowshape.turn.up.left.fill") }
                    .foregroundStyle(Color.userBubble)
            case .elsewhere, nil:
                Label("Handled in the session", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            if let at = card.answeredAt {
                Text(ChatDate.messageLabel(at)).foregroundStyle(.tertiary)
            }
        }
        .font(.footnote.weight(.medium))
    }

    /// One answer at a time; a failed one says so on the card and can be tried again.
    private func act(_ work: @escaping () async -> Bool) {
        AppHaptics.confirm()
        sending = true
        failed = false
        Task {
            let done = await work()
            sending = false
            failed = !done
        }
    }
}

/// A notification of an agent chat (a room), which has no session card.
private struct NotificationRow: View {
    let notification: DeliveredNotification

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            AgentAvatar(agentId: nil, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(notification.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(ChatDate.listLabel(notification.date))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Text(notification.body)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

import HappierKit
import SwiftUI

struct ChatItemView: View {
    let item: ChatItem
    let sessionId: String
    let tail: Bool

    var body: some View {
        switch item {
        case .userText(let message):
            if let origin = message.sessionMessageOrigin {
                SessionActivityRow(messageText: message.text, origin: origin, itemId: message.id, sessionId: sessionId,
                                   date: message.createdAt, transportStatus: message.isPending ? String(localized: "Queued") : nil)
            } else if let notice = message.sessionNotice {
                SessionActivityRow(notice: notice, itemId: message.id, sessionId: sessionId, date: message.createdAt,
                                   transportStatus: message.isPending ? String(localized: "Queued") : nil)
            } else {
                UserBubble(message: message, tail: tail, sessionId: sessionId)
            }
        case .agentText(let message):
            if message.isThinking {
                ThinkingRow(message: message)
            } else {
                AgentBubble(itemId: message.id, text: message.text, date: message.createdAt, seq: message.seq, tail: tail, sessionId: sessionId)
            }
        case .toolCall(let tool):
            if let sent = tool.sentFiles {
                SentFilesView(sent: sent, sessionId: sessionId, tail: tail)
            } else {
                ToolCallCard(tool: tool, sessionId: sessionId)
            }
        case .event(let event):
            EventRow(event: event)
        }
    }
}

private struct UserBubble: View {
    let message: UserText
    let tail: Bool
    let sessionId: String
    @Environment(HappierStore.self) private var store
    @Environment(\.openSessionFilePreview) private var openFilePreview
    @Environment(\.userBubbleColor) private var bubbleColor

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            // Sent files carry where they live (and maybe a preview); a message still being sent
            // only has this device's names and previews.
            let files = message.files.isEmpty ? message.attachments.map { MessageAttachment(name: $0) } : message.files
            let (media, unpreviewed) = files.tilesAndChips
            if !media.isEmpty {
                MessageAttachmentTiles(files: media, sessionId: sessionId, fromUser: true) { openFilePreview?($0) }
            }
            if !message.text.isEmpty || !unpreviewed.isEmpty {
                HStack {
                    Spacer(minLength: 56)
                    VStack(alignment: .leading, spacing: 6) {
                        if !message.text.isEmpty {
                            // Your Markdown renders like the agent's, in the bubble's light-on-blue
                            // palette (dark code blocks and tables, white links).
                            MarkdownText(message.text)
                                .environment(\.colorScheme, .dark)
                                .tint(.white)
                        }
                        ForEach(unpreviewed) { file in
                            MessageAttachmentChip(file: file, sessionId: sessionId) { openFilePreview?($0) }
                        }
                    }
                    .foregroundStyle(.white)
                    .bubblePadding(fromUser: true)
                    .background(bubbleColor, in: BubbleShape(fromUser: true, tail: tail))
                    .messageActions(text: message.text, date: message.createdAt, shape: BubbleShape(fromUser: true, tail: tail), selectionId: message.id,
                                    target: message.seq.map { MessageTarget(sessionId: sessionId, seq: $0, role: .user) })
                    .selectableMessage(id: message.id, markdown: message.text, fromUser: true, shape: BubbleShape(fromUser: true, tail: tail))
                    .opacity(message.isPending ? 0.7 : 1)
                }
            }
            if let seq = message.seq, !message.isPending {
                MessageVersionArrows(sessionId: sessionId, seq: seq)
            }
            if message.isPending {
                if let localId = message.localId, let error = store.failedSends[localId] {
                    VStack(alignment: .trailing, spacing: 5) {
                        Label("Not sent", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                        Text(error)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                        HStack(spacing: 8) {
                            Button("Delete", systemImage: "trash", role: .destructive) {
                                AppHaptics.warning()
                                withAnimation(.smooth(duration: 0.2)) { store.discardFailedSend(localId, in: sessionId) }
                            }
                            .accessibilityIdentifier("discard-send-\(localId)")
                            Button("Retry", systemImage: "arrow.clockwise") {
                                AppHaptics.confirm()
                                Task { await store.retrySend(localId, in: sessionId) }
                            }
                            .accessibilityIdentifier("retry-send-\(localId)")
                        }
                        .buttonStyle(.bordered)
                    }
                    .font(.caption)
                    .padding(.leading, 56)
                    .padding(.trailing, 6)
                } else if let localId = message.localId, store.undeliveredSends.contains(localId) {
                    // It left the line without reaching the agent: say so, and let it be dropped or sent again.
                    VStack(alignment: .trailing, spacing: 5) {
                        Label("Not delivered", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                        Text("It left the line without reaching the agent.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                        HStack(spacing: 8) {
                            Button("Delete", systemImage: "trash", role: .destructive) {
                                AppHaptics.warning()
                                withAnimation(.smooth(duration: 0.2)) { store.discardUndeliveredSend(localId, in: sessionId) }
                            }
                            .accessibilityIdentifier("discard-undelivered-\(localId)")
                            if message.attachments.isEmpty {
                                Button("Send Again", systemImage: "arrow.clockwise") {
                                    AppHaptics.confirm()
                                    Task { await store.sendUndeliveredAgain(localId, in: sessionId) }
                                }
                                .accessibilityIdentifier("resend-undelivered-\(localId)")
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    .font(.caption)
                    .padding(.leading, 56)
                    .padding(.trailing, 6)
                } else if let progress = message.localId.flatMap({ store.uploadProgress[$0] }) {
                    // Attachments still uploading to the computer.
                    HStack(spacing: 6) {
                        ProgressView(value: progress.fraction)
                            .frame(width: 80)
                            .tint(Color.userBubble)
                        Text("Uploading \(progress.fraction, format: .percent.precision(.fractionLength(0)))")
                            .monospacedDigit()
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 6)
                } else {
                    Text(message.attachments.isEmpty ? "Queued" : "Sending…")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 6)
                }
            }
        }
    }
}

private struct AgentBubble: View {
    let itemId: String
    let text: String
    let date: Date
    let seq: Int?
    let tail: Bool
    let sessionId: String
    @Environment(HappierStore.self) private var store
    @Environment(\.borrowedInto) private var borrowedInto
    @Environment(\.userBubbleColor) private var bubbleColor
    /// Its TL;DR is shown instead of it (`TLDRButton`).
    @State private var showsSummary = false

    var body: some View {
        let segments = MarkdownSegments.cached(text)
        let content = segments.filter { if case .options = $0 { false } else { true } }
        let options: [String] = segments.flatMap { segment -> [String] in if case .options(let items) = segment { items } else { [] } }
        let summary = showsSummary ? MessageSummaries.shared.summaries[itemId] : nil
        // Only for the record: there to be seen, but it doesn't call for attention.
        let isFYI = FYIMark.isOn(text)
        let isReading = MessageSpeaker.shared.isReading(text) || summary.map { MessageSpeaker.shared.isReading($0) } ?? false
        // What's read can be the message or its TL;DR; the light goes on whichever is shown.
        let sentenceRead = isReading && MessageSpeaker.shared.isReading(summary ?? text) ? MessageSpeaker.shared.sentenceIndex : nil
        VStack(alignment: .leading, spacing: 6) {
            if !content.isEmpty {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        MarkdownText(segments: summary.map { MarkdownSegments.cached($0) } ?? content)
                            .environment(\.sentenceRead, sentenceRead)
                            .opacity(isFYI ? 0.6 : 1)
                        if isFYI {
                            Label("FYI", systemImage: "speaker.slash")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("For your information, not read aloud")
                        }
                    }
                    // A `!` command it offers runs from its play button, sent like an option.
                    .environment(\.runCommand) { command in
                        Task { await store.send(command, to: borrowedInto ?? sessionId) }
                    }
                    .bubblePadding(fromUser: false)
                    .background(Color.agentBubble, in: BubbleShape(fromUser: false, tail: tail && options.isEmpty))
                    // The one being read aloud, to follow it with your eyes.
                    .overlay {
                        if isReading { BubbleShape(fromUser: false, tail: tail && options.isEmpty).stroke(bubbleColor.opacity(0.75), lineWidth: 1.5) }
                    }
                    .animation(.smooth(duration: 0.2), value: isReading)
                    .messageActions(text: text, spoken: summary, date: date, shape: BubbleShape(fromUser: false, tail: tail && options.isEmpty), selectionId: itemId,
                                    target: seq.map { MessageTarget(sessionId: sessionId, seq: $0, role: .assistant) })
                    .selectableMessage(id: itemId, markdown: text, fromUser: false, shape: BubbleShape(fromUser: false, tail: tail && options.isEmpty))
                    .tldr(id: itemId, text: text, showsSummary: $showsSummary)
                    if isReading {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption)
                            .foregroundStyle(bubbleColor)
                            .symbolEffect(.variableColor.iterative, isActive: !MessageSpeaker.shared.isPaused)
                            .accessibilityLabel("Being read aloud")
                    }
                    Spacer(minLength: isReading ? 18 : 40)
                }
            }
            if !options.isEmpty {
                // In a branch, its last borrowed reply's options continue the branch.
                let live = borrowedInto ?? sessionId
                ReplyOptions(options: options, elsewhere: ReplyElsewhere(
                    delegate: { option in await store.delegateOption(option, reply: text, in: live) },
                    newSession: { option in await store.delegateOptionToNewSession(option, reply: text, from: live) },
                    // As Fork from Here on this reply, with the option in the branch's composer.
                    fork: seq.map { seq in { option in Task { await store.fork(sessionId, upToSeq: seq, restoring: option) } } },
                    forking: store.forkingSessions.contains(sessionId)
                )) { option in
                    Task { await store.send(option, to: live) }
                }
            }
        }
    }
}

/// Where else a reply suggestion can go from its long press besides this conversation, lightest
/// first: a subagent of the session, a new session like it that you can carry on in, or a branch
/// of the conversation, the heaviest (it carries all of it).
struct ReplyElsewhere {
    /// Delegate to Subagent; whether it started.
    let delegate: (String) async -> Bool
    /// Delegate to New Session; whether it started.
    let newSession: (String) async -> Bool
    /// Fork with This…: a branch at the reply, opened with the option in its composer; nil while
    /// the reply isn't saved yet.
    let fork: ((String) -> Void)?
    /// A branch of this conversation is already being made.
    let forking: Bool
}

/// `<options>` reply suggestions: tap sends the text as your message; drag one into the composer
/// (or pick "Edit before sending") to change it first; long-press also copies it and, in a
/// session, sends it elsewhere (`ReplyElsewhere`). In a room, the one already picked (`chosen`) is
/// marked and the rest can't be picked again.
struct ReplyOptions: View {
    let options: [String]
    var chosen: String? = nil
    var elsewhere: ReplyElsewhere? = nil
    let onSelect: (String) -> Void
    @Environment(\.chatRowActions) private var rowActions
    @Environment(\.userBubbleColor) private var accent
    /// Options on their way to a subagent or a new session (a session takes a few seconds).
    @State private var handingOff: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(options, id: \.self) { option in
                Button {
                    AppHaptics.confirm()
                    onSelect(option)
                } label: {
                    Group {
                        if option == chosen {
                            Label { pill(option) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(accent) }
                        } else if handingOff.contains(option) {
                            Label { pill(option) } icon: { ProgressView().controlSize(.mini) }
                        } else {
                            pill(option)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(accent.opacity(0.2), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(accent.opacity(0.55), lineWidth: 1) }
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .disabled(chosen != nil || handingOff.contains(option))
                .opacity(chosen != nil && option != chosen ? 0.45 : 1)
                // Drawn by hand in the conversation's color under plain text: the Mac's glass shows
                // no tint, and colored text on it was too faint to read.
                .buttonStyle(.pressable)
                .onDrag {
                    rowActions?.replyDragStarted(option)
                    return NSItemProvider(object: option as NSString)
                } preview: {
                    pill(option)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                }
                .contextMenu {
                    Section {
                        if let rowActions {
                            Button("Edit before Sending", systemImage: "pencil") { AppHaptics.light(); rowActions.editInComposer(option) }
                        }
                        Button("Copy", systemImage: "doc.on.doc") { MessageClipboard.copy(option); AppHaptics.success() }
                    }
                    // From the lightest to the heaviest: the branch carries the whole conversation.
                    if let elsewhere, chosen == nil {
                        Section {
                            Button("Send Here", systemImage: "paperplane") { AppHaptics.confirm(); onSelect(option) }
                            Button("Delegate to Subagent", systemImage: "square.stack.3d.down.right") { handOff(option, elsewhere.delegate) }
                            Button("Delegate to New Session", systemImage: "plus.bubble") { handOff(option, elsewhere.newSession) }
                            if let fork = elsewhere.fork {
                                Button("Fork with This…", systemImage: "arrow.triangle.branch") { AppHaptics.confirm(); fork(option) }
                                    .disabled(elsewhere.forking)
                            }
                        }
                        .disabled(handingOff.contains(option))
                    }
                }
                .accessibilityHint("Sends this reply")
            }
        }
        .padding(.leading, 4)
    }

    /// Starts the option elsewhere, showing it on its way until it has started.
    private func handOff(_ option: String, _ start: @escaping (String) async -> Bool) {
        AppHaptics.confirm()
        handingOff.insert(option)
        Task {
            let started = await start(option)
            handingOff.remove(option)
            if started { AppHaptics.success() }
        }
    }

    private func pill(_ option: String) -> some View {
        Text(option)
            .font(.callout.weight(.medium))
            .multilineTextAlignment(.leading)
            .foregroundStyle(.primary)
    }
}

extension EnvironmentValues {
    /// How thinking shows here (`AccountSettings.thinkingDisplay`). Where it can't be put away with other steps,
    /// hidden is a line each.
    @Entry var thinkingDisplay = AccountSettings.ThinkingDisplay.open
}

private struct ThinkingRow: View {
    let message: AgentText
    @Environment(\.thinkingDisplay) private var display
    /// A thought with text shows it from the start, without a tap, unless Settings folds them to a line each; its
    /// caption folds or opens this one. A thought without text (the model kept it to itself) has nothing to open,
    /// so it has no chevron.
    @State private var flipped = false

    /// Claude's summaries end in blank lines.
    private var text: String { message.text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasText: Bool { !text.isEmpty }
    private var expanded: Bool { hasText && (display == .open) != flipped }

    var body: some View {
        HStack {
            // A thought bubble: the agent's gray, trailing off in small circles instead of a tail.
            VStack(alignment: .leading, spacing: 5) {
                if hasText {
                    Button {
                        AppHaptics.light()
                        withAnimation(.smooth(duration: 0.25)) { flipped.toggle() }
                    } label: {
                        caption
                    }
                    .buttonStyle(.pressable)
                    .accessibilityHint(expanded ? "Hides the thought process" : "Shows the thought process")
                } else {
                    caption
                }
                if expanded {
                    Text(text)
                        .font(.subheadline)
                        .italic()
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, expanded ? 10 : 7)
            .background(Color.agentBubble, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .thoughtTrail()
            Spacer(minLength: 40)
        }
        .onChange(of: display) { flipped = false }
    }

    /// The same line as a tool call or a work summary: icon, caption, chevron.
    private var caption: some View {
        HStack(spacing: 6) {
            Image(systemName: "brain")
                .font(.caption2)
                .frame(width: 14)
            Text("Thought process")
                .font(.caption.weight(.medium))
            if hasText {
                DisclosureChevron(expanded: expanded)
            }
        }
        .foregroundStyle(.secondary)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

/// "‹ 2/3 ›" under a message you edited, as in a Claude chat: each edit is a branch of the
/// conversation (`HappierStore.versions`), and the arrows open the next or previous one at that
/// message, in place of this one.
private struct MessageVersionArrows: View {
    let sessionId: String
    let seq: Int
    @Environment(HappierStore.self) private var store
    @Environment(\.windowConversation) private var window

    var body: some View {
        if let versions = store.versions(ofMessageAt: seq, in: sessionId) {
            HStack(spacing: 0) {
                Button("Previous Version", systemImage: "chevron.left") { show(versions.all[versions.current - 1]) }
                    .disabled(versions.current == 0)
                Text("\(versions.current + 1)/\(versions.all.count)")
                    .monospacedDigit()
                    .accessibilityLabel("Version \(versions.current + 1) of \(versions.all.count)")
                Button("Next Version", systemImage: "chevron.right") { show(versions.all[versions.current + 1]) }
                    .disabled(versions.current == versions.all.count - 1)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(VersionArrowStyle())
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.trailing, 2)
            .transition(.opacity)
        }
    }

    private func show(_ version: MessageVersion) {
        AppHaptics.selection()
        Task { await store.openVersion(version, show: window?.show) }
    }
}

/// A small arrow with a finger-sized target.
private struct VersionArrowStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: 30, minHeight: 28)
            .contentShape(.rect)
            .opacity(isEnabled ? (configuration.isPressed ? 0.5 : 1) : 0.35)
    }
}

private struct EventRow: View {
    let event: TranscriptEvent

    var body: some View {
        Group {
            if event.kind == "local-command" {
                // A command run in Claude Code ("Model: Opus 5.5", "/mcp"): a system line, not a message.
                Label(event.data["text"]?.stringValue ?? "", systemImage: "terminal")
                    .lineLimit(2)
                    .accessibilityLabel(Text("Command: \(event.data["text"]?.stringValue ?? "")"))
            } else if event.kind == "runtime-config-outcome" {
                // "Model changed to … · Effort High · 4:12 PM": when it changed.
                Text("\(label) · \(event.createdAt, format: .dateTime.hour().minute())")
            } else {
                Text(label)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private var label: String {
        switch event.kind {
        case "switch":
            event.data["mode"]?.stringValue == "local" ? String(localized: "Continued on the computer") : String(localized: "Continued remotely")
        case "fork":
            // Above it, the conversation this branch came from (`HappierStore.conversationItems`).
            event.data["title"]?.stringValue.map { String(localized: "Forked from \($0)") } ?? String(localized: "Forked from earlier context")
        case "message", "runtime-config-outcome":
            event.data["message"]?.stringValue ?? ""
        case "limit-reached":
            String(localized: "Usage limit reached")
        case "context-compaction":
            String(localized: "Context compacted")
        default:
            event.kind.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }
}

// MARK: - Message actions (long press)

/// Identifies a committed transcript message for Pin / Fork / Restore.
struct MessageTarget {
    let sessionId: String
    let seq: Int
    let role: MessagePins.Role
}

private struct MessageActionsModifier: ViewModifier {
    let text: String
    /// What Speak reads: what the bubble shows (its TL;DR while that's shown).
    let spoken: String
    let date: Date
    let shape: BubbleShape
    let selectionId: String?
    let target: MessageTarget?
    @Environment(HappierStore.self) private var store
    @Environment(\.chatRowActions) private var rowActions
    @Environment(\.borrowedInto) private var borrowedInto

    func body(content: Content) -> some View {
        let borrowed = borrowedInto != nil
        let pinned = !borrowed && (target.map { store.pins.isPinned(sessionId: $0.sessionId, seq: $0.seq) } ?? false)
        content
            #if os(iOS)
            .contentShape(.contextMenuPreview, shape)
            #endif
            .overlay(alignment: target?.role == .user ? .topLeading : .topTrailing) {
                if pinned {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(4)
                        .background(.background, in: Circle())
                        .offset(x: target?.role == .user ? -8 : 8, y: -8)
                        .accessibilityLabel("Pinned")
                }
            }
            .contextMenu {
                Section(date.formatted(date: .abbreviated, time: .shortened)) {
                    Button("Copy", systemImage: "doc.on.doc") { MessageClipboard.copy(text); AppHaptics.success() }
                    let speaking = MessageSpeaker.shared.isSpeaking(spoken)
                    Button(speaking ? "Stop Speaking" : "Speak", systemImage: speaking ? "stop.circle" : "speaker.wave.2") {
                        AppHaptics.light()
                        MessageSpeaker.shared.toggle(spoken, sessionId: borrowedInto ?? target?.sessionId)
                    }
                    if let selectionId, let rowActions {
                        Button("Read from Here", systemImage: "text.line.first.and.arrowtriangle.forward") { rowActions.readFromHere(selectionId) }
                    }
                    if let selectionId, let rowActions {
                        Button("Select Text", systemImage: "text.cursor") { rowActions.beginTextSelection(selectionId) }
                    }
                    if let selectionId, let rowActions {
                        Button("Select", systemImage: "checkmark.circle") { rowActions.beginMessageSelection(selectionId) }
                    }
                    if let target {
                        if !borrowed {
                            Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") {
                                AppHaptics.selection()
                                store.togglePin(sessionId: target.sessionId, seq: target.seq, role: target.role)
                            }
                        }
                        if target.seq > 0 {
                            // Going back, as in a Claude chat: a branch up to just before your message,
                            // with it back in the composer to edit (seq >= 2), which becomes another
                            // version of it; after a reply, a branch that continues from it.
                            let from = target.role == .user ? store.editTarget(forMessageAt: target.seq, in: target.sessionId)
                                : MessageVersion(sessionId: target.sessionId, seq: target.seq)
                            let editing = target.role == .user && from.seq >= 2
                            Button(editing ? "Edit from Here" : "Fork from Here", systemImage: editing ? "pencil" : "arrow.triangle.branch") {
                                AppHaptics.confirm()
                                // An edit may also put the files back; the conversation asks.
                                if editing, let rowActions { rowActions.editFromHere(MessageVersion(sessionId: target.sessionId, seq: target.seq), text) } else {
                                    Task { await store.fork(from.sessionId, upToSeq: from.seq, restoring: editing ? text : nil) }
                                }
                            }
                            .disabled(store.forkingSessions.contains(from.sessionId))
                        }
                        if !borrowed, target.role == .user, store.sessions[target.sessionId]?.canRollback(toUserMessageSeq: target.seq) == true {
                            Button("Restore to Here", systemImage: "arrow.uturn.backward", role: .destructive) {
                                AppHaptics.warning()
                                Task { await store.rollback(target.sessionId, toUserMessageSeq: target.seq, restoring: text) }
                            }
                        }
                    }
                }
            }
    }
}

extension View {
    /// Long-press "pop" with the message's date/time and its actions.
    /// `spoken`: what Speak reads when the bubble shows something else than `text` (its TL;DR).
    func messageActions(text: String, spoken: String? = nil, date: Date, shape: BubbleShape, selectionId: String? = nil, target: MessageTarget? = nil) -> some View {
        modifier(MessageActionsModifier(text: text, spoken: spoken ?? text, date: date, shape: shape, selectionId: selectionId, target: target))
    }
}

enum MessageClipboard {
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

/// What a conversation's rows can ask of it: one object per conversation, made once. Closures
/// handed down through the environment were new on every redraw of the conversation (a closure is
/// never equal to another), so every row re-ran on every streamed update even when only one
/// changed; this object keeps its identity, so the environment stays the same.
@MainActor
final class ChatRowActions {
    /// Enters message selection with the given transcript item preselected.
    var beginMessageSelection: (String) -> Void = { _ in }
    /// Reads aloud the given transcript item and the agent's messages after it.
    var readFromHere: (String) -> Void = { _ in }
    /// Puts text in the composer to edit before sending.
    var editInComposer: (String) -> Void = { _ in }
    /// Edit from Here on a message as the row shows it (`HappierStore.editFromHere`): branches
    /// from just before it with its text, first asking whether to put the files back too when the
    /// agent can. The conversation asks, so the question survives the row scrolling away.
    var editFromHere: (MessageVersion, String) -> Void = { _, _ in }
    /// Opens a message's text for selecting.
    var beginTextSelection: (String) -> Void = { _ in }
    /// Where the message being selected sits on screen, so a tap elsewhere can close it.
    var reportTextSelectionFrame: (CGRect) -> Void = { _ in }
    /// A reply suggestion started being dragged (a drop anywhere on the conversation lands it in
    /// the composer instead of attaching it as a file).
    var replyDragStarted: (String) -> Void = { _ in }
}

extension EnvironmentValues {
    /// The open conversation's row actions (set by the chat; nil elsewhere).
    @Entry var chatRowActions: ChatRowActions? = nil
}

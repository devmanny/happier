import HappierKit
import SwiftUI

/// What other sessions sent while the agent works, waiting in line under the header: one at a time, the next to
/// get in first, and the rest by swiping. They used to pile up at the end of the conversation, always below what
/// you had just written (Manny, Dec 2026). Touching one shows all it says and what can be done with it.
struct QueuedNotices: View {
    let messages: [PendingMessage]
    let sessionId: String
    let working: Bool
    @Environment(HappierStore.self) private var store
    @State private var opened: PendingMessage?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(messages.enumerated()), id: \.element.id) { index, message in
                    card(message, position: index + 1)
                        // The next one peeks out, so it's plain there are more.
                        .containerRelativeFrame(.horizontal) { width, _ in max(0, min(messages.count > 1 ? width - 36 : width, 420)) }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .contentMargins(.horizontal, 14, for: .scrollContent)
        .padding(.vertical, 4)
        .accessibilityIdentifier("queued-notices")
        .sheet(item: $opened) { message in
            QueuedNoticeSheet(message: message, title: title(message), sessionId: sessionId, working: working)
        }
    }

    private func card(_ message: PendingMessage, position: Int) -> some View {
        Button {
            AppHaptics.light()
            opened = message
        } label: {
            HStack(spacing: 10) {
                Image(systemName: message.sessionNotice?.kind.symbol ?? SessionNotice.Kind.messageSymbol)
                    .foregroundStyle(message.sessionNotice?.kind.color ?? .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title(message)).font(.footnote.weight(.semibold))
                    Text(says(message))
                        .font(.caption)
                        .foregroundStyle(message.isStuck ? Color.orange : Color.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if messages.count > 1 {
                    Text("\(position)/\(messages.count)").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
    }

    private func title(_ message: PendingMessage) -> String {
        if let origin = message.sessionMessageOrigin { return store.sessions[origin.senderSessionId]?.title ?? String(localized: "Another session") }
        let notice = message.sessionNotice
        return notice?.relatedSessionTitle ?? notice?.relatedSessionId.flatMap { store.sessions[$0]?.title } ?? String(localized: "Subagent")
    }

    /// What happened, and how what it said begins.
    private func says(_ message: PendingMessage) -> String {
        if message.isStuck { return String(localized: "Couldn't be delivered") }
        let text = message.sessionNotice.map { $0.detail ?? "" } ?? message.text
        let start = text.split(whereSeparator: \.isNewline).first.map { $0.replacingOccurrences(of: "**", with: "") }
        return [message.sessionNotice?.kind.phrase, start].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct QueuedNoticeSheet: View {
    let message: PendingMessage
    let title: String
    let sessionId: String
    let working: Bool
    @Environment(HappierStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                // As it is now: it may have changed state since it was touched. Once it got in, what it said stays
                // to be read.
                PendingBubble(message: store.pendingQueues[sessionId]?.first { $0.id == message.id } ?? message,
                              sessionId: sessionId, working: working, startsExpanded: true)
                    .padding(.horizontal, 14)
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .sheetCloseButton()
        }
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 360)
        #endif
        // "View Session" goes there.
        .onChange(of: store.openRequest) { dismiss() }
    }
}

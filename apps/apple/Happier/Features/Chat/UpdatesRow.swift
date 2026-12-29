import HappierKit
import SwiftUI

/// What other sessions reported, one after another, in one line ("3 updates from your sessions · 1 failed");
/// tap to see each, and what the agent did about it.
struct UpdatesRow: View {
    let items: [ChatItem]
    let sessionId: String
    /// An item to show, folded or not (a search result).
    var showing: String?
    @State private var expanded = false

    var body: some View {
        let updates = SessionUpdates(items)
        VStack(alignment: .leading, spacing: 4) {
            Button {
                AppHaptics.light()
                withAnimation(.smooth(duration: 0.25)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bubble.left.and.bubble.right").font(.caption)
                    Text(headline(updates)).lineLimit(1)
                    if updates.failed > 0 { Text("· \(updates.failed) failed").foregroundStyle(.red).fixedSize() }
                    if updates.waiting > 0 { Text(updates.waiting == 1 ? "· 1 needs you" : "· \(updates.waiting) need you").foregroundStyle(.orange).fixedSize() }
                    DisclosureChevron(expanded: expanded)
                    Spacer(minLength: 0)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.vertical, 3)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityHint(expanded ? "Hides the updates" : "Shows each update")
            .accessibilityIdentifier("session-updates")

            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(ChatRow.groupTools(items)) { row in
                        switch row {
                        case .item(let item): ChatItemView(item: item, sessionId: sessionId, tail: false)
                        case .tools(let tools, _): ToolGroupRow(tools: tools, sessionId: sessionId)
                        case .work, .updates: EmptyView()
                        }
                    }
                }
                .padding(.leading, 10)
                .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 1).padding(.leading, 2) }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .onChange(of: showing, initial: true) { _, id in
            if let id, items.contains(where: { $0.id == id }) { expanded = true }
        }
    }

    /// One alone says whose it is.
    private func headline(_ updates: SessionUpdates) -> String {
        guard updates.count == 1, case .userText(let said)? = items.first else { return String(localized: "\(updates.count) updates from your sessions") }
        guard let notice = said.sessionNotice else { return String(localized: "Message from another session") }
        let title = notice.relatedSessionTitle ?? String(localized: "A session")
        return switch notice.kind {
        case .turnCompleted: String(localized: "\(title) finished")
        case .stopped: String(localized: "\(title) stopped")
        case .childAdopted, .childReleased, .parentLinked, .parentDetached: String(localized: "Sessions rearranged")
        // The color after it says what's wrong.
        case .turnFailed, .blockedPermission, .blockedQuestion: title
        }
    }
}

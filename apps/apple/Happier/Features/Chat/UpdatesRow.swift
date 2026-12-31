import HappierKit
import SwiftUI

/// What other sessions reported, one after another, in a capsule with how many there were and what went wrong;
/// touching it shows each, and what the agent did about it.
struct UpdatesRow: View {
    let items: [ChatItem]
    let sessionId: String
    /// An item to show, folded or not (a search result).
    var showing: String?
    @State private var expanded = false

    var body: some View {
        let updates = SessionUpdates(items)
        GlassFold(expanded: $expanded) {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.and.bubble.right").font(.caption)
                Text(updates.count, format: .number).monospacedDigit()
                if updates.failed > 0 { Text("\(updates.failed) failed").foregroundStyle(.red).fixedSize() }
                if updates.waiting > 0 { Text(updates.waiting == 1 ? "1 needs you" : "\(updates.waiting) need you").foregroundStyle(.orange).fixedSize() }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(headline(updates))
            .accessibilityHint(expanded ? "Hides the updates" : "Shows each update")
            .accessibilityIdentifier("session-updates")
        } content: {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(items) { ChatItemView(item: $0, sessionId: sessionId, tail: false) }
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

import HappierKit
import SwiftUI

/// The agent's steps between two messages: a capsule with how many there were. One touch opens them all, each in
/// words, and one more on a step what it ran and what came back; there was a line inside a line inside a line
/// (Manny, Dec 2026). While they run it says what the agent is doing.
struct WorkRow: View {
    let steps: [ChatItem]
    let inProgress: Bool
    let startedAt: Date?
    let endedAt: Date?
    let sessionId: String
    /// An item to show, folded or not (a search result).
    var showing: String?
    @State private var expanded = false

    var body: some View {
        let shown = steps.filter { !$0.isWordlessThought }
        GlassFold(expanded: $expanded) {
            Group {
                if inProgress, let current = steps.last {
                    HStack(spacing: 8) {
                        // The Happier mark while it runs (Core Animation, so it costs nothing per frame).
                        HappierSpinner(size: HappierSpinner.mini)
                        Text(Self.words(current)).font(.footnote.weight(.medium)).lineLimit(1)
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "terminal").font(.caption)
                        Text(shown.count, format: .number).font(.caption.weight(.semibold)).monospacedDigit()
                        if expanded {
                            Spacer(minLength: 8)
                            if let duration { Text(duration).font(.caption) }
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label(count: shown.count))
            .accessibilityHint(expanded ? "Hides the steps" : "Shows every step")
        } content: {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(shown) { step in
                    switch step {
                    case .toolCall(let tool): ToolCallCard(tool: tool, sessionId: sessionId)
                    case .agentText(let thought):
                        // Put away in Settings: here it's read without one more touch.
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            StepIcon(systemName: "brain")
                            Text(thought.text.trimmingCharacters(in: .whitespacesAndNewlines))
                                .font(.subheadline)
                                .italic()
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 3)
                    default: ChatItemView(item: step, sessionId: sessionId, tail: false)
                    }
                }
            }
        }
        .onChange(of: showing, initial: true) { _, id in
            if let id, steps.contains(where: { $0.id == id }) { expanded = true }
        }
    }

    private func label(count: Int) -> String {
        if inProgress, let current = steps.last { return String(localized: "Working: \(Self.words(current))") }
        let steps = count == 1 ? String(localized: "1 step") : String(localized: "\(count) steps")
        return duration.map { String(localized: "\(steps), \($0)") } ?? steps
    }

    private var duration: String? {
        let seconds = ChatRow.workDuration(steps: steps, startedAt: startedAt, endedAt: endedAt)
        guard seconds >= 1 else { return nil }
        return Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }

    private static func words(_ step: ChatItem) -> String {
        switch step {
        case .toolCall(let tool): ToolRendering.words(tool)
        case .agentText(let text): text.isThinking ? String(localized: "Thinking") : String(text.text.prefix(80))
        case .userText(let text): String(text.text.prefix(80))
        case .event(let event): event.summary
        }
    }
}

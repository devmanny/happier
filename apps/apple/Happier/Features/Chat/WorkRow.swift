import HappierKit
import SwiftUI

/// The agent's work folded into a single line ("Worked for 3m 12s"); tap to see every step, and what it said
/// on the way to its answer. While it runs, the step in progress.
struct WorkRow: View {
    let steps: [ChatItem]
    let inProgress: Bool
    let startedAt: Date?
    let endedAt: Date?
    let sessionId: String
    /// An item to show, folded or not (a search result).
    var showing: String?
    @State private var expanded = false

    private var failed: Bool {
        steps.contains { if case .toolCall(let tool) = $0 { tool.state == .error } else { false } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                AppHaptics.light()
                withAnimation(.smooth(duration: 0.25)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    // The Happier mark while it runs (Core Animation, so it costs nothing per frame).
                    if inProgress {
                        HappierSpinner(size: HappierSpinner.mini)
                    } else {
                        Image(systemName: "checkmark.circle")
                            .font(.caption)
                    }
                    Text(inProgress && !expanded ? steps.last.map(Self.summary) ?? headline : headline)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    DisclosureChevron(expanded: expanded)
                    Spacer(minLength: 4)
                    if failed {
                        Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(.red)
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.vertical, 3)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(headline)
            .accessibilityHint(expanded ? "Hides the steps" : "Shows every step")

            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(ChatRow.groupTools(steps)) { row in
                        switch row {
                        case .item(let item): ChatItemView(item: item, sessionId: sessionId, tail: false)
                        case .tools(let tools, _): ToolGroupRow(tools: tools, sessionId: sessionId)
                        case .work, .updates: EmptyView()
                        }
                    }
                }
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle().fill(.quaternary).frame(width: 1).padding(.leading, 2)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.trailing, 40)
        .onChange(of: showing, initial: true) { _, id in
            if let id, steps.contains(where: { $0.id == id }) { expanded = true }
        }
    }

    private var headline: String {
        if inProgress { return String(localized: "Working") }
        let seconds = ChatRow.workDuration(steps: steps, startedAt: startedAt, endedAt: endedAt)
        guard seconds >= 1 else { return String(localized: "Worked") }
        let duration = Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
        return String(localized: "Worked for \(duration)")
    }

    private static func summary(_ step: ChatItem) -> String {
        switch step {
        case .toolCall(let tool): [ToolPresentation.name(for: tool), ToolPresentation.summary(tool)].compactMap { $0 }.joined(separator: " ")
        case .agentText(let text): text.isThinking ? String(localized: "Thinking") : String(text.text.prefix(80))
        case .userText(let text): String(text.text.prefix(80))
        case .event(let event): event.summary
        }
    }
}

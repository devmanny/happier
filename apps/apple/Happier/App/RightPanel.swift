import HappierKit
import SwiftUI

/// What the right panel shows: the account's tasks, or what Oído hears.
enum RightPanelTab: String {
    case tasks, oido
}

/// The panel beside the detail (iPad and Mac): Tasks or Oído, switched at its top. Each keeps its
/// controls inside the panel, apart from the open conversation's in the window's bar.
struct RightPanelView: View {
    let openSessionId: String?
    @AppStorage("rightPanel.tab") private var tab: RightPanelTab = .tasks

    var body: some View {
        VStack(spacing: 0) {
            Picker("Panel", selection: $tab) {
                Text("Tasks").tag(RightPanelTab.tasks)
                Text("Oído").tag(RightPanelTab.oido)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)
            switch tab {
            case .tasks: TasksView(presentation: .panel, openSessionId: openSessionId)
            case .oido: OidoPanelView(openSessionId: openSessionId)
            }
        }
    }
}

/// A search field inside a panel (the window's bar belongs to the detail beside it).
struct PanelSearchField: View {
    let prompt: LocalizedStringKey
    @Binding var text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .pointerHover()
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("Clear"))
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
        .background(.fill.tertiary, in: .capsule)
    }
}

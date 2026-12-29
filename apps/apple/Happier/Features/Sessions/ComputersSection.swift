import HappierKit
import SwiftUI

/// "Computers" in the session list, under the agents and in a panel of its own so the two don't read as one
/// thing: each of your machines with its icon, its light and its whole name, and straight into its terminal
/// or its screen, without going through a session that happens to run there (Manny's ask, Dec 2026).
/// Touching the name opens its page: rename it, its icon, its daemon, removing it. A view of its own:
/// machines report in all the time, and only this panel is drawn again. Folds like the other sections.
struct ComputersSection: View {
    let drawer: Bool
    /// The list presents them: a row comes and goes with the scroll.
    @Binding var screenMachineId: String?
    @Binding var terminalPlace: TerminalPlace?
    let details: (Machine) -> Void
    let newSession: (NewSessionDraft) -> Void
    @Environment(HappierStore.self) private var store
    @Environment(\.sessionListOnScreen) private var onScreen

    var body: some View {
        if !store.machines.isEmpty {
            CollapsibleListSection("Computers", key: "computers", count: store.machines.count, drawer: drawer) {
                // "Online" is a heartbeat within the last minute.
                TimelineView(.periodic(from: .now, by: onScreen ? 30 : 3_600)) { context in
                    let now = store.presenceDate(context.date)
                    VStack(spacing: 0) {
                        ForEach(store.machines) { machine in
                            if machine.id != store.machines.first?.id { Divider().padding(.leading, 54) }
                            ComputerRow(machine: machine, online: machine.isOnline(at: now), screenMachineId: $screenMachineId,
                                        terminalPlace: $terminalPlace, details: { details(machine) }, newSession: newSession)
                        }
                    }
                    .background(.fill.quaternary, in: .rect(cornerRadius: 18, style: .continuous))
                }
                .listRowInsets(EdgeInsets(top: 2, leading: drawer ? 12 : 4, bottom: 6, trailing: drawer ? 12 : 4))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .selectionDisabled()
            }
        }
    }
}

private struct ComputerRow: View {
    let machine: Machine
    let online: Bool
    @Binding var screenMachineId: String?
    @Binding var terminalPlace: TerminalPlace?
    let details: () -> Void
    let newSession: (NewSessionDraft) -> Void
    @Environment(HappierStore.self) private var store

    var body: some View {
        HStack(spacing: 8) {
            Button {
                AppHaptics.light()
                details()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: store.machineIcon(machine.id, host: machine.host).rawValue)
                        .font(.body)
                        .frame(width: 30, height: 30)
                        .overlay(alignment: .bottomTrailing) {
                            Circle()
                                .fill(online ? Color.green : Color.secondary)
                                .frame(width: 8, height: 8)
                                .background(Circle().fill(.background).padding(-2))
                        }
                    // Whole, in as many lines as it takes: people name their computers as they like.
                    Text(machine.name)
                        .font(.callout)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundStyle(online ? .primary : .secondary)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerHover()
            .accessibilityValue(online ? Text("Online") : Text("Offline"))
            .accessibilityHint(Text("Shows its details"))
            .accessibilityIdentifier("computer-row-\(machine.id)")
            button("Terminal", symbol: "terminal") { terminalPlace = .machine(machine.id) }
            if machine.canShareScreen {
                button("View Screen", symbol: "display") { screenMachineId = machine.id }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 9)
        .frame(minHeight: 54)
        .contentShape(Rectangle())
        .contextMenu {
            if machine.canShareScreen {
                Button("View Screen", systemImage: "display") { screenMachineId = machine.id }.disabled(!online)
            }
            Button("Terminal", systemImage: "terminal") { terminalPlace = .machine(machine.id) }.disabled(!online)
            if let draft = NewSessionDraft(on: machine) {
                Button("New Session Here", systemImage: "plus.bubble") { newSession(draft) }.disabled(!online)
            }
            Button("Details", systemImage: "info.circle", action: details)
        }
    }

    private func button(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.body)
                .foregroundStyle(online ? AnyShapeStyle(Color.userBubble) : AnyShapeStyle(.tertiary))
                .frame(width: 42, height: 36)
                .background(online ? AnyShapeStyle(Color.userBubble.opacity(0.15)) : AnyShapeStyle(.fill.quaternary),
                            in: .rect(cornerRadius: 11, style: .continuous))
                .contentShape(.rect)
        }
        // Each button by itself, not the whole row.
        .buttonStyle(.plain)
        .pointerHover()
        .disabled(!online)
        .accessibilityLabel(Text("\(Text(title)), \(machine.name)"))
        .help(Text(title))
    }
}

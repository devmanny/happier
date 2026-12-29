import HappierKit
import SwiftUI

/// "Computers" in the session list, under the agents: each of your machines with its icon, whether it's
/// reachable, and straight into its screen or a terminal, without going through a session that happens to
/// run there (Manny's ask, Dec 2026). A view of its own: machines report in all the time, and only these
/// rows are drawn again. Folds like the other sections.
struct ComputersSection: View {
    let drawer: Bool
    /// The list presents them: a row comes and goes with the scroll.
    @Binding var screenMachineId: String?
    @Binding var terminalPlace: TerminalPlace?
    @Environment(HappierStore.self) private var store

    var body: some View {
        if !store.machines.isEmpty {
            CollapsibleListSection("Computers", key: "computers", count: store.machines.count, drawer: drawer) {
                ForEach(store.machines) { machine in
                    ComputerRow(machine: machine, drawer: drawer, screenMachineId: $screenMachineId, terminalPlace: $terminalPlace)
                }
            }
        }
    }
}

private struct ComputerRow: View {
    let machine: Machine
    let drawer: Bool
    @Binding var screenMachineId: String?
    @Binding var terminalPlace: TerminalPlace?
    @Environment(HappierStore.self) private var store
    @Environment(\.sessionListOnScreen) private var onScreen

    var body: some View {
        // "Online" is a heartbeat within the last minute.
        TimelineView(.periodic(from: .now, by: onScreen ? 30 : 3_600)) { context in
            row(online: machine.isOnline(at: store.presenceDate(context.date)))
        }
        .sessionListRow(drawer: drawer)
        .selectionDisabled()
        .accessibilityIdentifier("computer-row-\(machine.id)")
    }

    private func row(online: Bool) -> some View {
        HStack(spacing: SessionListView.avatarGap) {
            Image(systemName: store.machineIcon(machine.id, host: machine.host).rawValue)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: SessionListView.drawerAvatar)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(machine.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Circle().fill(online ? Color.green : Color.secondary).frame(width: 6, height: 6)
                    Text(online ? "Online" : "Offline").font(.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            button("Terminal", symbol: "terminal", online: online) { terminalPlace = .machine(machine.id) }
            if machine.canShareScreen {
                button("View Screen", symbol: "display", online: online) { screenMachineId = machine.id }
            }
        }
    }

    private func button(_ title: LocalizedStringKey, symbol: String, online: Bool, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.body)
                .frame(width: 44, height: 36)
                .contentShape(.rect)
        }
        // Each button by itself, not the whole row.
        .buttonStyle(.borderless)
        .pointerHover()
        .disabled(!online)
        .accessibilityLabel(Text("\(Text(title)), \(machine.name)"))
        .help(Text(title))
    }
}

import HappierKit
import SwiftUI

/// "Move to Another Machine…": which machine, which folder there, and whether the project's files go
/// too. The move itself is followed in the conversation (`MovingNotice`), so this closes on Move.
struct MoveSessionSheet: View {
    let sessionId: String
    @Environment(HappierStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var machineId: String?
    /// Another folder than the one it has now.
    @State private var chosenFolder: String?
    /// The user's own choice about the files; until then `copiesFiles` decides.
    @State private var copyChoice: Bool?
    @State private var includesEnvFiles = true
    @State private var kind: SessionMove.ProjectKind?
    /// Whether the folder is already on the chosen machine; nil until it says.
    @State private var folderIsThere: Bool?
    @State private var choosingFolder = false

    /// `machineId`: the computer chosen on the way here; it can still be changed.
    init(sessionId: String, to machineId: String? = nil) {
        self.sessionId = sessionId
        _machineId = State(initialValue: machineId)
    }

    private var session: Session? { store.sessions[sessionId] }
    private var source: Machine? { store.machines.first { $0.id == session?.machineId } }
    private var others: [Machine] { store.machines.filter { $0.id != session?.machineId } }
    private var target: Machine? { others.first { $0.id == machineId } }
    private var home: String? { session?.metadata["homeDir"]?.stringValue ?? source?.homeDir }
    /// A project that is already there is usually the one to go on in, not one to copy beside it.
    private var copiesFiles: Bool { canCopy && (copyChoice ?? (folderIsThere != true)) }
    private var canCopy: Bool { SessionMove.canCopyFiles(from: session?.path, home: home) }

    /// Where it will work: the chosen folder, or the same one under that machine's home.
    private var folder: String? {
        chosenFolder ?? session?.path.map { SessionMove.path($0, from: home, to: target?.homeDir) }
    }

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 15)) { context in
                form(now: store.presenceDate(context.date))
            }
            .navigationTitle("Move Session")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        AppHaptics.light()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move") { move() }
                        .disabled(target?.isOnline(at: store.presenceDate(.now)) != true || source?.isOnline(at: store.presenceDate(.now)) != true)
                        .accessibilityIdentifier("move-session-confirm")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
        .task {
            await store.refreshMachines()
            if machineId == nil { machineId = others.first { $0.isOnline(at: store.presenceDate(.now)) }?.id }
        }
        .task {
            if let path = session?.path, let machineId = session?.machineId { kind = await store.projectKind(of: path, on: machineId) }
        }
        .task(id: [machineId, folder]) {
            folderIsThere = nil
            guard let machineId, let folder else { return }
            let isThere = await store.hasFolder(folder, on: machineId)
            guard !Task.isCancelled else { return }
            folderIsThere = isThere
        }
        .sheet(isPresented: $choosingFolder) {
            if let target {
                FolderBrowserView(machine: target, recents: Machine.recentDirectories(machineId: target.id, sessions: Array(store.sessions.values))) { path in
                    chosenFolder = path
                }
                #if os(macOS)
                .frame(minWidth: 460, minHeight: 560)
                #endif
            }
        }
    }

    private func form(now: Date) -> some View {
        Form {
            Section {
                ForEach(others) { machine in
                    let online = machine.isOnline(at: now)
                    Button {
                        guard machine.id != machineId else { return }
                        AppHaptics.selection()
                        machineId = machine.id
                        chosenFolder = nil
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(machine.name).foregroundStyle(online ? .primary : .secondary)
                                Text(online ? "Online" : "Offline").font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if machine.id == machineId {
                                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .foregroundStyle(.primary)
                    .disabled(!online)
                    .accessibilityAddTraits(machine.id == machineId ? .isSelected : [])
                }
                if others.isEmpty {
                    Text("There's no other machine on your account yet.").foregroundStyle(.secondary)
                }
            } header: {
                Text("Move To")
            } footer: {
                if let source, !source.isOnline(at: now) {
                    Text("\(source.name) is offline. The session can move once it's back.")
                } else if session?.status() == .working {
                    Label("The agent is working. Moving now cuts off what it's doing.", systemImage: "exclamationmark.triangle")
                } else {
                    Text("The agent stops here and goes on there with the same conversation. Anything it left running stops too.")
                }
            }
            if let target {
                Section {
                    if let folder {
                        Text(display(folder, on: target))
                            .font(.callout.monospaced())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button("Choose Another Folder…", systemImage: "folder") {
                        AppHaptics.light()
                        choosingFolder = true
                    }
                    if chosenFolder != nil {
                        Button("Use the Same Folder", systemImage: "arrow.uturn.backward") {
                            AppHaptics.light()
                            chosenFolder = nil
                        }
                    }
                } header: {
                    Text("Folder on \(target.name)")
                } footer: {
                    folderNote(target)
                }
                Section {
                    Toggle("Copy the Project's Files", isOn: Binding(get: { copiesFiles }, set: { copyChoice = $0 }))
                        .disabled(!canCopy)
                    if copiesFiles, kind != .plain {
                        Toggle("Include .env Files", isOn: $includesEnvFiles)
                    }
                } footer: {
                    filesNote
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func folderNote(_ target: Machine) -> some View {
        switch folderIsThere {
        case true? where copiesFiles:
            Text("This folder is already on \(target.name). It isn't touched: the copy goes in a new folder beside it.")
        case true?:
            Text("This folder is already on \(target.name). The agent goes on in it as it is.")
        case false? where !copiesFiles:
            Text("This folder isn't on \(target.name) yet, so the agent starts in an empty one.")
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var filesNote: some View {
        if !canCopy {
            Text("The session works in your whole home folder, which isn't copied. Only the conversation moves.")
        } else if !copiesFiles {
            Text("Only the conversation moves.")
        } else {
            switch kind {
            case .plain?:
                Text("This folder isn't a Git project, so everything in it is copied, however much it is. The files here stay as they are.")
            case .worktree?:
                Text("This is a Git worktree: its files are copied without their Git history. What Git ignores, like node_modules, isn't. The files here stay as they are.")
            default:
                Text("Copies the project with its Git history and the changes you haven't committed. What Git ignores, like node_modules, isn't. The files here stay as they are.")
            }
        }
    }

    private func display(_ path: String, on machine: Machine) -> String {
        guard let home = machine.homeDir, path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    private func move() {
        guard let machineId else { return }
        AppHaptics.confirm()
        let plan = SessionMove.Plan(machineId: machineId, folder: chosenFolder, copiesFiles: copiesFiles,
                                    includesEnvFiles: includesEnvFiles && kind != .plain)
        // The store follows it to the end, whatever is on screen.
        Task { [store, sessionId] in
            if await store.moveSession(sessionId, plan) { AppHaptics.success() }
        }
        dismiss()
    }
}

/// The conversation is on its way to another machine (`HappierStore.moveSession`): how far it is, and
/// a way to call it off while there still is one.
struct MovingNotice: ViewModifier {
    let sessionId: String
    @Environment(HappierStore.self) private var store

    func body(content: Content) -> some View {
        let move = store.sessionMoves[sessionId]
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if let move {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Moving to \(name(of: move))")
                            Text(label(move.step)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            if let done = fraction(move.step) { ProgressView(value: done) }
                        }
                        .accessibilityElement(children: .combine)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if move.canCancel {
                            Button("Cancel") {
                                AppHaptics.warning()
                                Task { await store.cancelMove(sessionId) }
                            }
                            .buttonStyle(.borderless)
                            .pointerHover()
                        }
                    }
                    .font(.footnote)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.bar)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.smooth(duration: 0.3), value: move)
    }

    private func name(of move: SessionMove.Progress) -> String {
        store.machines.first { $0.id == move.machineId }?.name ?? String(localized: "another machine")
    }

    private func fraction(_ step: SessionMove.Step) -> Double? {
        switch step {
        case .copyingFiles(let done), .copyingConversation(let done): done
        default: nil
        }
    }

    private func label(_ step: SessionMove.Step) -> String {
        switch step {
        case .preparing: String(localized: "Preparing…")
        case .copyingFiles(let done?): String(localized: "Copying the files · \(done.formatted(.percent.precision(.fractionLength(0))))")
        case .copyingFiles: String(localized: "Copying the files…")
        case .copyingConversation(let done?): String(localized: "Copying the conversation · \(done.formatted(.percent.precision(.fractionLength(0))))")
        case .copyingConversation: String(localized: "Copying the conversation…")
        case .starting: String(localized: "Starting the agent there…")
        case .finishing: String(localized: "Finishing…")
        case .cancelling: String(localized: "Cancelling…")
        }
    }
}

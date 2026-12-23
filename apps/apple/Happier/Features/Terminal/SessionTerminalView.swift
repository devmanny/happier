import HappierKit
@preconcurrency import SwiftTerm
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A session's terminal: the shell its machine's daemon runs in the session's folder
/// (`MachineTerminal`), drawn by SwiftTerm. Opened from the conversation's ⓘ menu.
struct SessionTerminalView: View {
    let sessionId: String
    @Environment(HappierStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let terminal = store.terminal(forSession: sessionId) {
                    TerminalScreen(terminal: terminal)
                } else {
                    ContentUnavailableView("No Terminal", systemImage: "terminal",
                                           description: Text("This session doesn't say which machine it runs on."))
                }
            }
            .navigationTitle("Terminal")
            .navigationSubtitle(folder ?? "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            #endif
        }
    }

    /// The folder the shell starts in, named as the sidebar names it.
    private var folder: String? {
        store.sessions[sessionId]?.path.map { ($0 as NSString).lastPathComponent }
    }
}

/// The shell and what there is to say about it: opening, refused, ended, or as wide as it started.
private struct TerminalScreen: View {
    let terminal: MachineTerminal
    @State private var confirmingRestart = false

    var body: some View {
        TerminalSurface(terminal: terminal)
            .background(Color.black)
            .overlay { cover }
            .safeAreaInset(edge: .bottom, spacing: 0) { notice }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Restart", systemImage: "arrow.clockwise") { confirmingRestart = true }
                }
            }
            .confirmationDialog("Restart the terminal?", isPresented: $confirmingRestart, titleVisibility: .visible) {
                Button("Restart", role: .destructive) { terminal.restart() }
            } message: {
                Text("The shell and anything running in it will end.")
            }
    }

    @ViewBuilder private var cover: some View {
        switch terminal.state {
        case .opening:
            ProgressView().controlSize(.large).tint(.white)
        case .failed(_, let message):
            ContentUnavailableView {
                Label("Can't Open the Terminal", systemImage: "terminal")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { terminal.retry() }.buttonStyle(.borderedProminent)
            }
            .background(Color.black)
            .environment(\.colorScheme, .dark)
        case .running, .exited:
            EmptyView()
        }
    }

    @ViewBuilder private var notice: some View {
        if case .exited(let code) = terminal.state {
            TerminalNotice(text: code.map { $0 == 0 ? Text("The shell ended.") : Text("The shell ended (code \($0)).") } ?? Text("The shell ended."),
                           action: "Start Again") { terminal.restart() }
        } else if terminal.state == .running, terminal.keepsAnotherWidth {
            // The installed daemon can't change a running shell's size (`MachineTerminal`).
            TerminalNotice(text: Text("This terminal keeps the width it was opened with."), action: "Restart to Fit") {
                confirmingRestart = true
            }
        }
    }
}

/// One line under the terminal with the one thing to do about it.
private struct TerminalNotice: View {
    let text: Text
    let action: LocalizedStringKey
    let perform: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            text.font(.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button(action, action: perform).font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(white: 0.12))
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - SwiftTerm

#if os(iOS)
private struct TerminalSurface: UIViewRepresentable {
    let terminal: MachineTerminal

    func makeCoordinator() -> TerminalBridge { TerminalBridge(terminal: terminal) }

    func makeUIView(context: Context) -> TerminalView {
        let size: CGFloat = UIDevice.current.userInterfaceIdiom == .phone ? 12 : 13
        let view = TerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: size, weight: .regular))
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = UIColor(white: 0.92, alpha: 1)
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {}

    static func dismantleUIView(_ view: TerminalView, coordinator: TerminalBridge) { coordinator.detach() }
}
#else
private struct TerminalSurface: NSViewRepresentable {
    let terminal: MachineTerminal

    func makeCoordinator() -> TerminalBridge { TerminalBridge(terminal: terminal) }

    func makeNSView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = NSColor(white: 0.92, alpha: 1)
        context.coordinator.attach(view)
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {}

    static func dismantleNSView(_ view: TerminalView, coordinator: TerminalBridge) { coordinator.detach() }
}
#endif

/// Between SwiftTerm's view and the shell: what the shell prints goes to the view, what you type
/// and the view's size go to the shell.
@MainActor
private final class TerminalBridge: @preconcurrency TerminalViewDelegate {
    private let terminal: MachineTerminal
    private weak var view: TerminalView?
    private var settling: Task<Void, Never>?
    private var opened = false

    init(terminal: MachineTerminal) {
        self.terminal = terminal
    }

    func attach(_ view: TerminalView) {
        self.view = view
        view.terminalDelegate = self
        terminal.onOutput = { [weak view] text in view?.feed(text: text) }
        // Scrollback, then the screen and its modes (CSI 3 J, RIS).
        terminal.onRestart = { [weak view] in view?.feed(text: "\u{1b}[3J\u{1b}c") }
        settle()
    }

    func detach() {
        settling?.cancel()
        terminal.onOutput = { _ in }
        terminal.onRestart = {}
        terminal.close()
    }

    /// Opens the shell once the view is on screen and its size has stopped changing (laid out, and
    /// on an iPhone with the keyboard up). The installed daemon can't change a shell's size later,
    /// so it should start at the size it will be typed in.
    private func settle() {
        guard !opened else { return }
        settling?.cancel()
        settling = Task { [weak self] in
            while !Task.isCancelled, let view = self?.view, view.window == nil {
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard !Task.isCancelled, let self, let view = self.view else { return }
            self.focus(view)
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, !self.opened else { return }
            let size = view.getTerminal()
            self.opened = true
            self.terminal.open(cols: size.cols, rows: size.rows)
        }
    }

    private func focus(_ view: TerminalView) {
        #if os(iOS)
        if !view.isFirstResponder { _ = view.becomeFirstResponder() }
        #else
        if view.window?.firstResponder !== view { view.window?.makeFirstResponder(view) }
        #endif
    }

    // MARK: TerminalViewDelegate

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        if opened { terminal.resize(cols: newCols, rows: newRows) } else { settle() }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        terminal.send(String(decoding: data, as: UTF8.self))
    }

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        // Only the web: what a program prints isn't trusted to open anything else.
        guard let url = URL(string: link), url.scheme == "https" || url.scheme == "http" else { return }
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func bell(source: TerminalView) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

// MARK: - Opening it

/// Opens a session's terminal: a window of its own on a Mac, full screen elsewhere.
private struct SessionTerminalPresenter: ViewModifier {
    @Binding var sessionId: String?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content.fullScreenCover(item: Binding(get: { sessionId.map(SessionTerminalTarget.init) }, set: { sessionId = $0?.id })) { target in
            SessionTerminalView(sessionId: target.id)
        }
        #else
        content.onChange(of: sessionId) { _, id in
            guard let id else { return }
            openWindow(id: SessionTerminalWindow.id, value: id)
            sessionId = nil
        }
        #endif
    }
}

private struct SessionTerminalTarget: Identifiable {
    let id: String
}

extension View {
    func sessionTerminal(sessionId: Binding<String?>) -> some View {
        modifier(SessionTerminalPresenter(sessionId: sessionId))
    }
}

#if os(macOS)
/// One window per session's terminal.
struct SessionTerminalWindow: View {
    static let id = "session-terminal"
    @Binding var sessionId: String?
    @Environment(HappierStore.self) private var store

    var body: some View {
        Group {
            if let sessionId {
                SessionTerminalView(sessionId: sessionId)
            } else {
                ContentUnavailableView("No Session Selected", systemImage: "terminal")
            }
        }
        .task { store.restore() }
    }
}
#endif

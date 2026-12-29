import HappierKit
import LocalAuthentication
import SwiftUI
#if os(macOS)
import AppKit
import ServiceManagement
#endif

/// Settings → Remote Screen: how this device views a Mac and, on a Mac, whether others may view
/// and control it.
struct RemoteScreenSettingsView: View {
    @AppStorage(RemoteScreenPreferences.requireUnlockKey) private var requireUnlock = RemoteScreenPreferences.requireUnlockDefault
    #if os(iOS)
    @AppStorage(RemoteScreenPreferences.inputModeKey) private var inputMode = RemoteScreenPreferences.inputMode
    #endif

    var body: some View {
        Form {
            #if os(macOS)
            ThisMacSection()
            #endif
            Section {
                Toggle(unlockTitle, isOn: $requireUnlock)
                #if os(iOS)
                Picker("Touches Act As", selection: $inputMode) {
                    Text("Touch").tag(RemoteScreenInputMode.touch)
                    Text("Trackpad").tag(RemoteScreenInputMode.trackpad)
                }
                #endif
            } header: {
                Text("Viewing a Mac")
            } footer: {
                #if os(iOS)
                Text("Touch: tap where you want to click, hold for a right click, pinch to zoom. Trackpad: move the pointer with one finger and tap to click. Two fingers scroll in both. Open a Mac's screen from its page in Machines or from a conversation's ⓘ menu.")
                #else
                Text("Open a Mac's screen from its page in Machines or from a conversation's ⓘ menu.")
                #endif
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Remote Screen")
    }

    private var unlockTitle: LocalizedStringKey {
        switch LAContext().biometryType {
        case .faceID: "Require Face ID"
        case .touchID: "Require Touch ID"
        case .opticID: "Require Optic ID"
        default: "Require Passcode"
        }
    }
}

#if os(macOS)
/// Allowing others to view and control this Mac: the helper's LaunchAgent and its two permissions.
/// The helper registers the agent itself (macOS refuses it from this sandboxed app): this section
/// leaves it a request and opens it, then reads its answer (`RemoteScreenAgent`).
private struct ThisMacSection: View {
    static let screenRecordingPane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    static let accessibilityPane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    @State private var agent: RemoteScreenAgent.State?
    @State private var pending: RemoteScreenAgent.Request?
    @State private var openError: String?
    @State private var host: RemoteScreenHostStatus?
    @State private var problem: String?
    @State private var agentsAllowed = false

    private var helperURL: URL { Bundle.main.bundleURL.appending(path: "Contents/Helpers/Happier Screen.app") }
    private var folder: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AttentionSnapshot.appGroup)?
            .appending(path: RemoteScreenHostStatus.folder)
    }

    /// What the helper last reported, or what the user just asked for while it answers.
    private var isOn: Bool {
        switch pending?.action {
        case .enable?: true
        case .disable?: false
        case .check?, nil: agent?.isOn ?? false
        }
    }

    private var allowed: Binding<Bool> {
        Binding(get: { isOn }, set: { send($0 ? .enable : .disable) })
    }

    var body: some View {
        Section {
            Toggle("Allow Viewing and Controlling This Mac", isOn: allowed)
            if agent?.status == .requiresApproval {
                LabeledContent("Needs Approval") {
                    Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("This Mac")
        } footer: {
            Text("Happier Screen runs in the background while this is on. Your other devices signed in to this account can then see this Mac's screen and control it; the menu bar shows when one does.")
        }
        .task {
            send(.check)
            while !Task.isCancelled {
                reload()
                try? await Task.sleep(for: pending == nil ? .seconds(2) : .milliseconds(300))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // The user may have changed a permission, or the agent in Login Items.
            recheck()
            send(.check)
        }
        if isOn {
            Section {
                Toggle("Let Agents Use This Mac", isOn: Binding(get: { agentsAllowed }, set: letAgents))
            } footer: {
                Text("Your agents can then read this Mac's windows, click and type in its apps, like someone sitting at it. They never write in password fields. The menu bar shows which session is using it, with a way to stop them all, which turns this off.")
            }
            Section {
                LabeledContent("Happier Screen") { Text(helperState) }
                if let reason = host?.problem, host?.isFresh() == true {
                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                }
                permissionRow("Screen & System Audio Recording", granted: host?.permissions.screen, pane: Self.screenRecordingPane)
                permissionRow("Accessibility", granted: host?.permissions.accessibility, pane: Self.accessibilityPane)
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([helperURL]) }
                    Button("Copy Path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(helperURL.path, forType: .string)
                    }
                    Spacer()
                    Button("Check Again") { recheck() }
                }
            } header: {
                Text("Permissions")
            } footer: {
                Text("Screen Recording lets your devices see this Mac; Accessibility lets them click and type. If Happier Screen isn't in the list, click +, press ⌘⇧G, paste the path (Copy Path), and choose Happier Screen. On macOS 27, scroll the sheet that opens and allow all five items before clicking Allow. Happier Screen restarts by itself to pick up Screen Recording.")
            }
        }
    }

    private var helperState: String {
        guard let host, host.isFresh() else { return String(localized: "Not running") }
        if let viewer = host.viewer { return String(localized: "\(viewer) is viewing") }
        switch host.relay {
        case .registered: return String(localized: "Ready")
        case .connecting: return String(localized: "Connecting…")
        case .failed: return String(localized: "Can't reach the relay")
        }
    }

    private func permissionRow(_ title: LocalizedStringKey, granted: Bool?, pane: URL) -> some View {
        LabeledContent {
            HStack {
                switch granted {
                case true?: Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case false?: Label("Not Allowed", systemImage: "xmark.circle.fill").foregroundStyle(.orange)
                case nil: Text("Unknown").foregroundStyle(.secondary)
                }
                if granted != true {
                    Button("Open Settings") { NSWorkspace.shared.open(pane) }
                }
            }
        } label: {
            Text(title)
        }
    }

    /// Leaves the helper a request and opens a new instance of it (a sandboxed app can't pass it
    /// arguments); `reload` picks up the answer. A check never replaces a request still in flight.
    private func send(_ action: RemoteScreenAgent.Request.Action) {
        if action == .check, pending != nil { return }
        guard let folder else {
            problem = String(localized: "Happier can't reach its shared folder.")
            return
        }
        let request = RemoteScreenAgent.Request(action: action)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try RemoteScreenAgent.encode(request).write(to: folder.appending(path: RemoteScreenAgent.requestFileName), options: .atomic)
        } catch {
            problem = error.localizedDescription
            return
        }
        if action != .check { problem = nil }
        pending = request
        openError = nil
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.addsToRecentItems = false
        let openError = $openError
        NSWorkspace.shared.openApplication(at: helperURL, configuration: configuration) { _, error in
            // Shown only if the helper never answers: an instance that quits right away may still
            // be reported as a failed launch.
            guard let text = error?.localizedDescription else { return }
            Task { @MainActor in openError.wrappedValue = text }
        }
    }

    private func letAgents(_ allowed: Bool) {
        do {
            guard let folder else { throw CocoaError(.fileNoSuchFile) }
            try ComputerControlSwitch.set(allowed, in: folder)
            agentsAllowed = allowed
        } catch {
            problem = error.localizedDescription
        }
    }

    private func reload() {
        agentsAllowed = ComputerControlSwitch.isOn(in: folder)
        if let data = folder.flatMap({ try? Data(contentsOf: $0.appending(path: RemoteScreenAgent.stateFileName)) }),
           let state = try? RemoteScreenAgent.decode(RemoteScreenAgent.State.self, from: data) {
            agent = state
        }
        if let request = pending {
            if agent?.answering == request.id {
                pending = nil
                if request.action != .check { problem = agent?.problem }
                if request.action == .enable, agent?.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else if Date().timeIntervalSince(request.requestedAt) > RemoteScreenAgent.answerTimeout {
                pending = nil
                if request.action != .check {
                    problem = String(localized: "Happier Screen didn't answer.") + (openError.map { " \($0)" } ?? "")
                }
            }
        }
        guard let data = folder.flatMap({ try? Data(contentsOf: $0.appending(path: RemoteScreenHostStatus.fileName)) }) else {
            host = nil
            return
        }
        host = try? RemoteScreenHostStatus.decode(data)
    }

    /// After the user may have changed a permission: the helper checks again (and restarts if
    /// Screen Recording was missing, so a new grant takes effect).
    private func recheck() {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(RemoteScreenHostStatus.recheckNotification), object: nil, userInfo: nil, deliverImmediately: true)
        reload()
    }
}
#endif

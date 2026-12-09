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
private struct ThisMacSection: View {
    static let agent = SMAppService.agent(plistName: "com.devmanny.happier.screenhost.plist")
    static let screenRecordingPane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    static let accessibilityPane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    @State private var agentStatus = Self.agent.status
    @State private var host: RemoteScreenHostStatus?
    @State private var problem: String?

    private var helperURL: URL { Bundle.main.bundleURL.appending(path: "Contents/Helpers/Happier Screen.app") }

    private var allowed: Binding<Bool> {
        Binding(get: { agentStatus == .enabled || agentStatus == .requiresApproval }, set: { setAllowed($0) })
    }

    var body: some View {
        Section {
            Toggle("Allow Viewing and Controlling This Mac", isOn: allowed)
            if agentStatus == .requiresApproval {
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
            while !Task.isCancelled {
                reload()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in recheck() }
        if agentStatus == .enabled || agentStatus == .requiresApproval {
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

    private func setAllowed(_ allowed: Bool) {
        problem = nil
        do {
            if allowed { try Self.agent.register() } else { try Self.agent.unregister() }
        } catch {
            problem = error.localizedDescription
        }
        agentStatus = Self.agent.status
        if allowed, agentStatus == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    private func reload() {
        agentStatus = Self.agent.status
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AttentionSnapshot.appGroup)?
            .appending(path: RemoteScreenHostStatus.folder).appending(path: RemoteScreenHostStatus.fileName),
              let data = try? Data(contentsOf: url) else {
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

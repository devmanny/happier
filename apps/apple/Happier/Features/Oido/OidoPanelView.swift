import HappierKit
import SwiftUI

/// The right panel's Oído: every device that sends what it hears, the chosen one's live
/// transcript, this device's conversation mode, and whether the open conversation listens.
struct OidoPanelView: View {
    let openSessionId: String?
    @Environment(OidoController.self) private var oido
    @Environment(HappierStore.self) private var store
    @AppStorage("oido.panel.source") private var chosenSource = ""
    @State private var filter = ""
    @State private var showSettings = false

    var body: some View {
        let live = oido.live!
        VStack(spacing: 0) {
            Group {
                if oido.machineId == nil {
                    ContentUnavailableView {
                        Label("Oído Isn't Set Up", systemImage: "ear")
                    } description: {
                        Text("Choose the Mac that transcribes, and what every device hears shows up here.")
                    } actions: {
                        Button("Oído Settings…") { showSettings = true }
                    }
                } else if let feed = live.feed {
                    let source = Self.selected(chosenSource, in: feed.sources, thisDevice: oido.deviceId)
                    VStack(spacing: 0) {
                        PanelSearchField(prompt: "Filter What Was Heard", text: $filter)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        if feed.sources.isEmpty {
                            ContentUnavailableView("Nothing Heard Lately", systemImage: "ear",
                                                   description: Text("Devices that listen show up here with what they hear."))
                                .frame(maxHeight: .infinity)
                        } else {
                            OidoSourcesList(sources: feed.sources, selected: source?.id, thisDevice: oido.deviceId) { chosenSource = $0 }
                            Divider()
                            if let source {
                                OidoTranscript(source: source, lines: lines(feed, source: source))
                            }
                        }
                        if let error = live.error {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                } else if let error = live.error {
                    ContentUnavailableView {
                        Label("No Live Transcript", systemImage: "ear.trianglebadge.exclamationmark")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await live.refresh() } }
                    }
                } else {
                    HappierSpinner(size: HappierSpinner.hero)
                }
            }
            // The panel's whole height, so the switcher above stays at the top and this footer at the bottom.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            OidoPanelFooter(openSessionId: openSessionId,
                            source: live.feed.flatMap { Self.selected(chosenSource, in: $0.sources, thisDevice: oido.deviceId) })
        }
        .task(id: oido.machineId) { await live.follow(fast: true) }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                OidoSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } }
                    }
            }
        }
    }

    private func lines(_ feed: OidoLiveFeed, source: OidoLiveFeed.Source) -> [OidoLiveFeed.Line] {
        let all = feed.lines(for: source.deviceId)
        let query = filter.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return all }
        return all.filter { $0.text.localizedStandardContains(query) || ($0.speaker?.localizedStandardContains(query) ?? false) }
    }

    /// The source chosen here, else this device, else the one heard last.
    static func selected(_ chosen: String, in sources: [OidoLiveFeed.Source], thisDevice: String) -> OidoLiveFeed.Source? {
        sources.first { $0.deviceId == chosen }
            ?? sources.first { $0.deviceId == thisDevice }
            ?? sources.max { ($0.lastChunkAt ?? .distantPast) < ($1.lastChunkAt ?? .distantPast) }
    }
}

/// The devices that sent what they heard in the last day.
private struct OidoSourcesList: View {
    let sources: [OidoLiveFeed.Source]
    let selected: String?
    let thisDevice: String
    let choose: (String) -> Void

    var body: some View {
        // Re-read every 15 s: a device stops being live without the feed changing.
        TimelineView(.periodic(from: .now, by: 15)) { context in
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(sources) { source in
                        row(source, now: context.date)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
            }
            .frame(maxHeight: CGFloat(min(sources.count, 4)) * 52 + 6)
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func row(_ source: OidoLiveFeed.Source, now: Date) -> some View {
        let live = source.isLive(at: now)
        return Button {
            AppHaptics.selection()
            choose(source.deviceId)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: source.isConversation ? "bubble.left.and.text.bubble.right" : "ear")
                    .foregroundStyle(live ? .green : .secondary)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(OidoDeviceName.display(source.deviceId)).font(.subheadline.weight(.medium))
                    Text(subtitle(source)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 6)
                if live {
                    Text("Now").font(.caption.weight(.semibold)).foregroundStyle(.green)
                } else if let last = source.lastChunkAt {
                    Text(last, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 48)
            .contentShape(.rect)
            .background(selected == source.deviceId ? AnyShapeStyle(.fill.secondary) : AnyShapeStyle(.clear),
                        in: .rect(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .pointerHoverRow(cornerRadius: 10)
        .accessibilityAddTraits(selected == source.deviceId ? .isSelected : [])
    }

    private func subtitle(_ source: OidoLiveFeed.Source) -> String {
        var parts: [String] = []
        if source.deviceId == thisDevice { parts.append(String(localized: "This device")) }
        parts.append(source.isConversation ? String(localized: "Conversation") : String(localized: "All day"))
        if !source.speakers.isEmpty { parts.append(source.speakers.joined(separator: " & ")) }
        return parts.joined(separator: " · ")
    }
}

/// One device's transcript, newest at the bottom, following it as it grows.
private struct OidoTranscript: View {
    let source: OidoLiveFeed.Source
    let lines: [OidoLiveFeed.Line]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Text(OidoDeviceName.display(source.deviceId)).font(.footnote.weight(.semibold))
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        if source.isLive(at: context.date) {
                            Text("LIVE")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.green.opacity(0.15), in: .capsule)
                        }
                    }
                }
                if lines.isEmpty {
                    Text("Nothing in the last 20 minutes.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(lines) { line in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            if let speaker = line.speaker {
                                Text(speaker).font(.caption.weight(.semibold))
                            }
                            Text(line.start, format: .dateTime.hour().minute())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(line.text)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(12)
        }
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
    }
}

/// This device's conversation mode, and the open conversation listening to the chosen source.
private struct OidoPanelFooter: View {
    let openSessionId: String?
    let source: OidoLiveFeed.Source?
    @Environment(OidoController.self) private var oido
    @Environment(HappierStore.self) private var store
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        @Bindable var oido = oido
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $oido.conversationMode) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Conversation Mode Here").font(.subheadline)
                    Text(oido.isListening ? "Sends at each pause, for calls and meetings" : "Oído is paused on this device")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            #if os(macOS)
            if oido.conversationMode {
                Toggle(isOn: $oido.callAudio) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Call Audio").font(.subheadline)
                        Text(oido.callAudioError ?? String(localized: "The call's side as “Ellos”, you as “Tú”"))
                            .font(.caption)
                            .foregroundStyle(oido.callAudioError == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                    }
                }
            }
            #endif
            if !oido.isListening, oido.machineId != nil {
                Button("Start Listening", systemImage: "ear") { Task { await oido.start() } }
                    .buttonStyle(.glass)
                    .glassHover()
            }
            if let openSessionId { listening(openSessionId) }
            if let failure {
                Text(failure).font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    @ViewBuilder
    private func listening(_ sessionId: String) -> some View {
        let live = oido.live!
        if let device = live.listeningDevice(for: sessionId) {
            HStack(spacing: 8) {
                Image(systemName: "ear.badge.waveform").foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("This conversation listens").font(.caption).foregroundStyle(.secondary)
                    Text(OidoDeviceName.display(device)).font(.subheadline.weight(.medium))
                }
                Spacer()
                Button("Stop") { run { try await live.stopListening(sessionId: sessionId) } }
                    .buttonStyle(.glass)
                    .glassHover()
                    .disabled(working)
            }
        } else {
            Button {
                guard let source else { return }
                let title = store.sessions[sessionId]?.title
                run { try await live.listen(sessionId: sessionId, to: source.deviceId, title: title) }
            } label: {
                Label(source.map { "Listen to \(OidoDeviceName.display($0.deviceId)) Here" } ?? String(localized: "Listen in This Conversation"),
                      systemImage: "ear.badge.waveform")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .glassHover()
            .disabled(source == nil || working)
            Text("Every minute and a half, what it hears goes to this conversation for feedback.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        AppHaptics.light()
        working = true
        failure = nil
        Task {
            do { try await action() } catch { failure = error.localizedDescription }
            working = false
        }
    }
}

/// "Listen with Oído…" from a conversation's ⓘ menu (the iPhone has no panel): pick the device
/// whose speech this conversation gets, or stop.
struct OidoListenSheet: View {
    let sessionId: String
    @Environment(OidoController.self) private var oido
    @Environment(HappierStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        let live = oido.live!
        NavigationStack {
            List {
                if let device = live.listeningDevice(for: sessionId) {
                    Section {
                        LabeledContent("Listening To", value: OidoDeviceName.display(device))
                        if let error = live.binding(for: sessionId)?.lastError {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                        Button("Stop Listening", role: .destructive) {
                            run { try await live.stopListening(sessionId: sessionId) }
                        }
                    }
                }
                Section {
                    ForEach(live.feed?.sources ?? []) { source in
                        Button {
                            let title = store.sessions[sessionId]?.title
                            run { try await live.listen(sessionId: sessionId, to: source.deviceId, title: title) }
                        } label: {
                            HStack {
                                Label(OidoDeviceName.display(source.deviceId),
                                      systemImage: source.isConversation ? "bubble.left.and.text.bubble.right" : "ear")
                                Spacer()
                                if live.listeningDevice(for: sessionId) == source.deviceId {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .disabled(working)
                    }
                } header: {
                    Text("Devices")
                } footer: {
                    if let error = live.error {
                        Text(error)
                    } else if let failure {
                        Text(failure)
                    } else {
                        Text("Every minute and a half, what that device hears goes to this conversation for feedback. Turn on Conversation Mode on that device for a call or a meeting.")
                    }
                }
            }
            .navigationTitle("Listen with Oído")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task(id: oido.machineId) { await live.follow(fast: true) }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        AppHaptics.light()
        working = true
        failure = nil
        Task {
            do {
                try await action()
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
            working = false
        }
    }
}

/// Above a conversation's composer while it listens to a device: which one, and a way to stop.
struct OidoListeningBar: View {
    let sessionId: String
    @Environment(OidoController.self) private var oido

    var body: some View {
        let live = oido.live!
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
            if let device = live.listeningDevice(for: sessionId) {
                Menu {
                    if let error = live.binding(for: sessionId)?.lastError {
                        Text(error)
                    }
                    Button("Stop Listening", systemImage: "ear") {
                        Task { try? await live.stopListening(sessionId: sessionId) }
                    }
                } label: {
                    Label("Listening to \(OidoDeviceName.display(device))", systemImage: "ear.badge.waveform")
                        .font(.footnote)
                }
                .menuIndicator(.hidden)
                .buttonStyle(.glass)
                .glassHover()
                .controlSize(.small)
                .padding(.top, 6)
                .transition(.opacity)
            }
        }
        // Slowly, while the conversation is open: enough to know whether it listens.
        .task(id: oido.machineId) {
            guard oido.machineId != nil else { return }
            await live.follow(fast: false)
        }
    }
}

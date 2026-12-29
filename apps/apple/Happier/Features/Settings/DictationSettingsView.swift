import HappierKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Settings › Dictation: which engine dictates on this device, and the Whisper models it downloads
/// (once, over the network) to dictate on the device itself: several can be kept, one is in use.
struct DictationSettingsView: View {
    @State private var engine: DictationEngine?
    /// The locale Automatic gives Apple's engines on this device, for its label.
    @State private var automatic: String?
    @State private var choices: [String] = []
    @AppStorage(Dictation.languageKey) private var chosenLanguage: String?
    @AppStorage(DictationStyle.openingMarksKey) private var openingMarks = true
    @AppStorage(DictationStyle.lowercaseKey) private var lowercase = false
    @AppStorage(DictationStyle.periodsKey) private var periods = true
    @State private var deleting: WhisperModel?
    private let library = WhisperModels.library

    var body: some View {
        Form {
            Section {
                LabeledContent("Engine", value: engine.map(Self.name) ?? "…")
                Picker("Language", selection: $chosenLanguage) {
                    Text(automaticTitle).tag(String?.none)
                    ForEach(choices, id: \.self) { code in
                        Text(Self.languageName(code)).tag(Optional(code))
                    }
                }
            } footer: {
                Text("Whisper runs on this device: your voice never leaves it. Until a Whisper model is downloaded, dictation uses Apple's speech recognition. Automatic: Whisper recognizes the language you speak, and Apple's speech recognition uses the last one Whisper heard (else your device's first). Choose a language to always dictate in it.")
            }
            Section {
                Toggle("Opening ¿ and ¡", isOn: $openingMarks)
                Toggle("Capital Letters", isOn: Binding(get: { !lowercase }, set: { lowercase = !$0 }))
                Toggle("Periods Between Sentences", isOn: $periods)
            } header: {
                Text("Writing Style")
            } footer: {
                Text("How dictation writes, in Happier and on the Happier keyboard. Off: questions end with only “?”, everything is lowercase (names too), and sentences run on with commas, with no closing period. Parentheses and quotes always open.")
            }
            Section {
                ForEach(WhisperModel.allCases) { model in
                    WhisperModelRow(model: model, library: library, deleting: $deleting)
                }
            } header: {
                Text("Whisper Models")
            } footer: {
                Text("Download one or more and tap the one to dictate with. Lighter models answer sooner but make more mistakes. Keep Happier open until a download finishes.")
            }
            DictationDiagnosticsSection(whisperInstalled: library.inUse != nil)
        }
        .formStyle(.grouped)
        .navigationTitle("Dictation")
        .task(id: library.inUse) { await refresh() }
        .task(id: chosenLanguage) { await refresh() }
        .confirmationDialog("Delete this Whisper model?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { model in
            Button("Delete \(model.title)", role: .destructive) {
                AppHaptics.warning()
                let folder = library.folder(of: model)
                library.delete(model)
                Task { await WhisperRuntime.shared.unload(.deleted, only: folder) }
            }
        } message: { model in
            if library.inUse == model, library.installedModels.count == 1 {
                Text("Dictation uses Apple's speech recognition until you download a model again.")
            } else {
                Text("You can download it again later.")
            }
        }
    }

    private func refresh() async {
        if choices.isEmpty {
            choices = await Dictation.languageChoices().sorted {
                Self.languageName($0).localizedStandardCompare(Self.languageName($1)) == .orderedAscending
            }
        }
        automatic = await Dictation.takeLanguage(chosen: nil).apple
        let language = await Dictation.takeLanguage(chosen: chosenLanguage)
        engine = await DictationRecognizers.engine(language: language.apple)
    }

    private var automaticTitle: String {
        // Whisper recognizes the language each take: no one language to name.
        if case .whisper = engine { return String(localized: "Automatic") }
        guard let automatic else { return String(localized: "Automatic") }
        return String(localized: "Automatic (\(Self.languageName(SpeechLanguage.languageCode(automatic))))")
    }

    /// A language in its own words (Español, English): how its speakers look for it.
    static func languageName(_ code: String) -> String {
        let own = Locale(identifier: code)
        return own.localizedString(forLanguageCode: code)?.capitalized(with: own) ?? code
    }

    static func name(_ engine: DictationEngine) -> String {
        switch engine {
        case .whisper(let model): String(localized: "Whisper \(model.title)")
        case .speechTranscriber: String(localized: "Apple Speech")
        case .speechRecognizer: String(localized: "Apple Speech (Classic)")
        }
    }
}

/// The last dictation and the Whisper model in memory: where to look when dictation was slow or
/// wrote nothing.
private struct DictationDiagnosticsSection: View {
    let whisperInstalled: Bool
    private let diagnostics = DictationDiagnostics.shared

    var body: some View {
        let take = diagnostics.lastTake
        if take != nil || whisperInstalled {
            Section {
                if let take {
                    LabeledContent("Last Dictation", value: take.date.formatted(.relative(presentation: .named)))
                    LabeledContent("Engine Used", value: Self.engine(take))
                    LabeledContent("First Words", value: take.firstText.map(Self.seconds) ?? String(localized: "None"))
                    if take.whisperPasses > 0, let slowest = take.slowestPass {
                        LabeledContent("Whisper Passes", value: String(localized: "\(take.whisperPasses) · slowest \(Self.seconds(slowest))"))
                    }
                    if let loudest = take.loudestLevel, let background = take.backgroundLevel {
                        // Whisper reads only speech 12 dB above the room or louder than -35 dB
                        // (`DictationSpeech`): with less it heard none.
                        LabeledContent("Voice · Room", value: "\(Self.decibels(loudest)) · \(Self.decibels(background))")
                    }
                    LabeledContent("Device", value: Self.device(take))
                }
                if whisperInstalled {
                    LabeledContent("Whisper Model", value: Self.model(diagnostics.whisperStatus))
                    if let load = diagnostics.whisperStatus.lastLoadSeconds {
                        LabeledContent("Last Load", value: Self.seconds(load))
                    }
                }
            } header: {
                Text("Diagnostics")
            } footer: {
                Text("The last dictation on this device: which engine wrote it, and how long the first words took.")
            }
        }
    }

    private static func engine(_ take: DictationReport) -> String {
        let name = DictationSettingsView.name(take.engine)
        switch take.fallback {
        case nil: return name
        case .whisperNotLoaded: return String(localized: "\(name) · Whisper wasn't loaded")
        case .whisperTooSlow: return String(localized: "\(name) · Whisper was too slow")
        case .whisperFailed: return String(localized: "\(name) · Whisper failed")
        }
    }

    private static func device(_ take: DictationReport) -> String {
        var parts: [String] = []
        switch ProcessInfo.ThermalState(rawValue: take.thermalState) {
        case .fair: parts.append(String(localized: "Warm"))
        case .serious: parts.append(String(localized: "Hot"))
        case .critical: parts.append(String(localized: "Very Hot"))
        default: break
        }
        if take.lowPowerMode { parts.append(String(localized: "Low Power Mode")) }
        return parts.isEmpty ? String(localized: "Normal") : parts.joined(separator: " · ")
    }

    private static func model(_ status: WhisperModelStatus) -> String {
        let since = status.since.map { " · " + $0.formatted(.relative(presentation: .named)) } ?? ""
        let name = status.model.map { " · " + $0.title } ?? ""
        switch status.phase {
        case .loaded: return String(localized: "Loaded") + name + since
        case .loading: return String(localized: "Loading…") + name + since
        case .failed: return String(localized: "Failed: \(status.failure ?? "")")
        case .notLoaded:
            switch status.unloaded {
            case .background: return String(localized: "Not loaded · app left the screen") + since
            case .lowMemory: return String(localized: "Not loaded · low memory") + since
            case .deleted, nil: return String(localized: "Not loaded")
            }
        }
    }

    private static func decibels(_ value: Float) -> String {
        String(localized: "\(Int(value.rounded())) dB")
    }

    private static func seconds(_ value: TimeInterval) -> String {
        guard value >= 60 else { return String(localized: "\(value.formatted(.number.precision(.fractionLength(1)))) s") }
        return Duration.seconds(value).formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated))
    }
}

/// One model: download it, tap it to dictate with it, delete it.
private struct WhisperModelRow: View {
    let model: WhisperModel
    let library: WhisperModelLibrary
    @Binding var deleting: WhisperModel?

    private var runsHere: Bool { model.runs(onDeviceSupporting: WhisperModels.deviceSupports) }
    private var inUse: Bool { library.inUse == model }

    var body: some View {
        let state = library.state(of: model)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button {
                    guard case .installed = state, !inUse else { return }
                    AppHaptics.light()
                    library.use(model)
                    // Loaded now, so the next dictation doesn't wait for it.
                    if let folder = library.folder(of: model) { Task { await WhisperRuntime.shared.warmUp(folder) } }
                } label: {
                    HStack(spacing: 12) {
                        selection(state)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.title)
                            if Self.recommendsHere, model == .recommended {
                                Text("Recommended for iPhone")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tint)
                            }
                            Text(detail(state))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointerHover()
                .accessibilityAddTraits(inUse ? .isSelected : [])
                action(state)
            }
            switch state {
            case .downloading(let fraction):
                ProgressView(value: fraction)
            case .preparing:
                ProgressView()
                    .progressViewStyle(.linear)
            case .failed(let message):
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
            case .absent, .installed:
                EmptyView()
            }
        }
        .padding(.vertical, 2)
    }

    /// The recommendation is for an iPhone.
    private static var recommendsHere: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    /// A downloaded model is a choice: filled when it dictates, empty to choose it.
    @ViewBuilder private func selection(_ state: WhisperModelLibrary.State) -> some View {
        Group {
            if case .installed = state {
                Image(systemName: inUse ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(inUse ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            } else {
                Image(systemName: "circle").hidden()
            }
        }
        .font(.title3)
    }

    private func detail(_ state: WhisperModelLibrary.State) -> String {
        let size = Self.megabytes(model.downloadBytes)
        switch state {
        case .downloading(let fraction):
            return String(localized: "Downloading… \(Self.megabytes(Int64(Double(model.downloadBytes) * fraction))) of \(size)")
        case .preparing:
            return String(localized: "Preparing for this device. The first time takes a few minutes.")
        case .installed(let bytes):
            let place = inUse ? String(localized: "In use") : String(localized: "Downloaded")
            return "\(place) · \(model.summary) · \(Self.megabytes(bytes))"
        case .absent, .failed:
            return runsHere ? "\(model.summary) · \(size)" : String(localized: "Not available on this device")
        }
    }

    @ViewBuilder private func action(_ state: WhisperModelLibrary.State) -> some View {
        switch state {
        case .absent, .failed:
            if runsHere {
                Button(state == .absent ? "Download" : "Try Again") {
                    AppHaptics.light()
                    Task { await download() }
                }
                .buttonStyle(.glass)
                .glassHover()
                .disabled(library.isBusy)
            }
        case .downloading, .preparing:
            Button("Cancel", role: .cancel) {
                library.cancel()
            }
            .buttonStyle(.glass)
        case .installed:
            Button("Delete", role: .destructive) {
                deleting = model
            }
            .buttonStyle(.glass)
            .tint(.red)
        }
    }

    /// The screen stays on meanwhile: a locked phone suspends the app and the download stops.
    private func download() async {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        #endif
        await library.download(model)
        if library.inUse == model { AppHaptics.success() }
    }

    private static func megabytes(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file, allowedUnits: [.mb, .gb]))
    }
}

extension WhisperModel {
    var title: String {
        switch self {
        case .largeV3Turbo: String(localized: "Large v3 Turbo")
        case .small: String(localized: "Small")
        case .base: String(localized: "Base")
        case .tiny: String(localized: "Tiny")
        }
    }

    /// Speed and accuracy in Spanish, as measured (see `WhisperModel`).
    var summary: String {
        switch self {
        case .largeV3Turbo: String(localized: "Most accurate, slower")
        case .small: String(localized: "Accurate, fast")
        case .base: String(localized: "Some mistakes, faster")
        case .tiny: String(localized: "Many mistakes, fastest")
        }
    }
}

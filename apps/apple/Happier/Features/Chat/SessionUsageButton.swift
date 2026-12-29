import HappierKit
import SwiftUI

/// How much of its limits a session has used: its own context, and the provider's week.
@MainActor
struct SessionUsage {
    let sessionId: String
    let context: ContextUsage?
    let window: Int?
    let provider: ProviderUsage?
    let weekly: ProviderUsage.Meter?
    let agentName: String?

    init?(_ sessionId: String, in store: HappierStore) {
        guard let session = store.sessions[sessionId] else { return nil }
        let controls = store.controls(for: sessionId)
        self.sessionId = sessionId
        context = store.transcripts[sessionId]?.contextUsage
        window = context.flatMap { controls?.contextWindow(for: $0) }
        provider = store.usage(for: sessionId)
        weekly = provider?.weeklyLimit(modelId: controls.flatMap { $0.selectedModelId != "default" ? $0.selectedModelId : $0.appliedModelId })
        agentName = session.agentId.flatMap { Agent.displayNames[$0] }
    }

    var contextFraction: Double? {
        guard let context, let window, window > 0 else { return nil }
        return min(max(Double(context.usedTokens) / Double(window), 0), 1)
    }
    var weeklyFraction: Double? { weekly.map { $0.usedPercent / 100 } }
}

/// One toolbar control: session context outside, the provider's weekly limit inside.
struct SessionUsageButton: View {
    let usage: SessionUsage
    @State private var showDetails = false

    var body: some View {
        Button {
            AppHaptics.light()
            showDetails = true
        } label: {
            ZStack {
                ring(fraction: usage.contextFraction, tint: .primary, diameter: 20)
                ring(fraction: usage.weeklyFraction, tint: usage.weekly == nil ? .secondary : .primary, diameter: 11)
            }
            .frame(width: 24, height: 24)
        }
        .accessibilityLabel(Text("Usage statistics"))
        .accessibilityValue(accessibilityValue)
        .help(Text("Recorded tokens, session context and account usage"))
        .popover(isPresented: $showDetails) {
            SessionUsageDetails(usage: usage)
                .frame(width: 310)
                .frame(maxHeight: 480)
                .presentationCompactAdaptation(.popover)
        }
    }

    private func ring(fraction: Double?, tint: Color, diameter: CGFloat) -> some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.18),
                            style: StrokeStyle(lineWidth: 2.75, dash: fraction == nil ? [1, 3] : []))
            if let fraction {
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(tint, style: StrokeStyle(lineWidth: 2.75, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.smooth, value: fraction)
            }
        }
        .frame(width: diameter, height: diameter)
    }

    private var accessibilityValue: Text {
        let context = usage.contextFraction.map { String(localized: "Session context \(Int(($0 * 100).rounded()))% used") }
        let weekly = usage.weekly.map { String(localized: "\($0.label): \(Int($0.usedPercent.rounded()))% used") }
        return Text([context, weekly].compactMap { $0 }.joined(separator: ", "))
    }
}

/// The same details from the ⓘ menu, where the bar has no ring.
struct SessionUsageSheet: View {
    let sessionId: String
    @Environment(HappierStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let usage = SessionUsage(sessionId, in: store) { SessionUsageDetails(usage: usage) }
            }
            .navigationTitle("Usage")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct SessionUsageDetails: View {
    let usage: SessionUsage

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SessionTokenDetails(sessionId: usage.sessionId)
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Label("Session Context", systemImage: "circle")
                        .font(.headline)
                    if let context = usage.context, let window = usage.window, let fraction = usage.contextFraction {
                        Text("\(Int((fraction * 100).rounded()))% used · \(context.usedTokens.formatted(.number.notation(.compactName))) of \(window.formatted(.number.notation(.compactName))) tokens")
                            .monospacedDigit()
                        ProgressView(value: fraction).tint(.primary)
                        Text("Outer ring · The agent compacts its context automatically when it fills up.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Context usage is not available yet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Label("Weekly Usage", systemImage: "circle.inset.filled")
                        .font(.headline)
                    if let weekly = usage.weekly {
                        Text(weekly.label).font(.subheadline.weight(.medium))
                        quotaDetails(weekly)
                    } else {
                        Text("Weekly usage is not available yet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Text("Inner ring · \(usage.agentName ?? String(localized: "Provider"))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let plan = usage.provider?.planLabel {
                        Text("Plan: \(plan.capitalized)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if let provider = usage.provider {
                    let otherMeters = provider.meters.filter { $0.id != usage.weekly?.id }
                    if !otherMeters.isEmpty {
                        Divider()
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Other Limits").font(.headline)
                            ForEach(otherMeters) { meter in
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(meter.label).font(.subheadline.weight(.medium))
                                    quotaDetails(meter)
                                }
                            }
                        }
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func quotaDetails(_ meter: ProviderUsage.Meter) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("\(Int(meter.usedPercent.rounded()))% used")
                .monospacedDigit()
            ProgressView(value: meter.usedPercent, total: 100).tint(.primary)
            if let reset = meter.resetsAt {
                Text("Resets \(reset.formatted(.dateTime.weekday(.wide))) at \(reset.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SessionTokenDetails: View {
    let sessionId: String
    @Environment(HappierStore.self) private var store

    var body: some View {
        let summary = store.tokenSummary(sessionId)
        VStack(alignment: .leading, spacing: 6) {
            Label("Recorded Tokens", systemImage: "number.circle").font(.headline)
            LabeledContent("This session", value: count(summary.own))
            if summary.descendantCount > 0 {
                LabeledContent("Descendants (\(summary.descendantCount))", value: count(summary.descendants))
                LabeledContent("Tree total", value: count(summary.total))
            }
            if summary.missingCount > 0 {
                Text("Reports unavailable for \(summary.missingCount) sessions. Totals are partial.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Text("Input, output and cached tokens reported by agents. Older or unsupported agents may omit usage. Includes known descendants only; these counts do not measure context size or a share of your provider quota.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Refresh token reports", systemImage: "arrow.clockwise") {
                Task { await store.loadSessionTokenUsage(sessionId, refresh: true) }
            }
            .font(.footnote)
        }
        .monospacedDigit()
        .task(id: SessionTokenSummary.memberIds(sessionId, parents: store.sessionUsageParents)) {
            await store.loadSessionTokenUsage(sessionId)
        }
    }

    private func count(_ value: Int?) -> String {
        value.map { $0.formatted() } ?? String(localized: "Unavailable")
    }
}

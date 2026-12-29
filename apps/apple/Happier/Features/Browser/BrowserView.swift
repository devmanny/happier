import HappierKit
import SwiftUI
import WebKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Integrated browser over the shared `BrowserModel`, laid out like Safari: on the iPhone a glass
/// bar at the bottom; on the Mac and iPad tabs above the navigation and address bar.
struct BrowserView: View {
    @Environment(BrowserModel.self) private var browser
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    var inSheet = false

    var body: some View {
        layout
            .onAppear { browser.viewAppeared() }
            .onDisappear { browser.viewDisappeared() }
    }

    @ViewBuilder private var layout: some View {
        #if os(macOS)
        desktop
        #else
        if sizeClass == .compact {
            BrowserPage()
                .safeAreaInset(edge: .bottom, spacing: 0) { BrowserPhoneBar(inSheet: inSheet) }
                .toolbar(.hidden, for: .navigationBar)
        } else {
            desktop
        }
        #endif
    }

    private var desktop: some View {
        BrowserPage()
            .safeAreaInset(edge: .top, spacing: 0) {
                BrowserNavigationBar()
            }
            .sheetCloseButton(inSheet)
            .toolbar {
                // Native placement reserves the Mac window controls and iPad's
                // system chrome; never overlay the logo on the title bar.
                ToolbarItem(placement: .navigation) {
                    Image("BrowserIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 28, height: 28)
                        .accessibilityLabel(Text("Happier"))
                        .help("Happier")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.fixed, placement: .navigation)
                ToolbarItem(placement: .principal) {
                    BrowserTabStrip()
                        .frame(minWidth: 200, idealWidth: 760, maxWidth: 1600)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .primaryAction) {
                    Button { browser.newTab() } label: { Label("New Tab", systemImage: "plus") }
                        .keyboardShortcut("t", modifiers: .command)
                        .help("New Tab")
                }
            }
            #if os(macOS)
            .toolbar(removing: .title)
            #else
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle(browser.selectedTab.map(browser.tabTitle) ?? "Browser")
    }
}

/// Navigation belongs to the selected tab, below the row that selects it.
private struct BrowserNavigationBar: View {
    @Environment(BrowserModel.self) private var browser
    @FocusState private var addressFocused: Bool
    @State private var typed = ""

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                BrowserBackButton().frame(width: controlSize, height: controlSize).pointerHover()
                BrowserForwardButton().frame(width: controlSize, height: controlSize).pointerHover()
            }
            .buttonStyle(.plain)
            .labelStyle(.iconOnly)
            .frame(width: controlSize * 2 + 4)
            Spacer(minLength: 0)
            BrowserAddressField(compact: false, focused: $addressFocused, typed: $typed)
                .frame(maxWidth: 720)
                .overlay(alignment: .top) {
                    if addressFocused {
                        BrowserSuggestions(typed: typed) { addressFocused = false }
                            .frame(maxWidth: 720)
                            .offset(y: 44)
                    }
                }
            Spacer(minLength: 0)
            Group {
                if let url = browser.selectedTab?.url {
                    ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .pointerHover()
                        .help("Share")
                }
            }
            .frame(width: controlSize * 2 + 4, height: controlSize, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        // The suggestions hang below the bar, over the page.
        .zIndex(1)
    }

    private var controlSize: CGFloat {
        #if os(macOS)
        30
        #else
        44
        #endif
    }
}

// MARK: - Page

/// The selected tab's page, a start page for an empty tab, and a thin loading line on top.
private struct BrowserPage: View {
    @Environment(BrowserModel.self) private var browser

    var body: some View {
        ZStack(alignment: .top) {
            if let tab = browser.selectedTab {
                BrowserWebView(tab: tab).id(tab.id)
                if tab.url == nil, !tab.isLoading { BrowserStartPage() }
                BrowserLoadingLine(tab: tab)
            } else {
                BrowserStartPage()
            }
        }
    }
}

private struct BrowserLoadingLine: View {
    let tab: BrowserTab

    var body: some View {
        GeometryReader { proxy in
            Capsule()
                .fill(.tint)
                .frame(width: proxy.size.width * max(0.05, tab.estimatedProgress), height: 2.5)
                .opacity(tab.isLoading ? 1 : 0)
                .animation(.easeOut(duration: 0.25), value: tab.estimatedProgress)
                .animation(.easeOut(duration: 0.4), value: tab.isLoading)
        }
        .frame(height: 2.5)
        .allowsHitTesting(false)
    }
}

/// What an empty tab shows: the browser's name, and the tabs agents are working in.
private struct BrowserStartPage: View {
    @Environment(BrowserModel.self) private var browser

    var body: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)
            Image(systemName: "safari")
                .font(.system(size: 52, weight: .thin))
                .foregroundStyle(.tint)
            Text("Happier Browser")
                .font(.title2.weight(.semibold))
            Text("Your agents work in their own tabs here, signed in with the same accounts as you.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            let agentTabs = browser.tabs.filter { $0.sessionId != nil }
            if !agentTabs.isEmpty {
                VStack(spacing: 8) {
                    ForEach(agentTabs) { tab in
                        Button { browser.selectedTabId = tab.id } label: {
                            HStack(spacing: 10) {
                                BrowserTabMark(tab: tab)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(browser.sessionTitle(tab.sessionId ?? "")).font(.subheadline.weight(.medium))
                                    Text(tab.pageTitle).font(.caption).foregroundStyle(.secondary)
                                }
                                .lineLimit(1)
                                Spacer(minLength: 0)
                                AgentSparkle(tab: tab)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .frame(maxWidth: 360)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .pointerHover()
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16))
                    }
                }
                .padding(.top, 10)
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }
}

// MARK: - Address

/// Safari-style address: the site's host centered while browsing; the full address, selected,
/// while typing. Reload/stop and the agent's ✨ sit inside it. Its focus belongs to the bar, which
/// rearranges around it while typing.
private struct BrowserAddressField: View {
    @Environment(BrowserModel.self) private var browser
    let compact: Bool
    var focused: FocusState<Bool>.Binding
    /// What the user has typed since focusing the field; empty until they change the address.
    @Binding var typed: String
    @State private var text = ""
    @State private var selection: TextSelection?
    @State private var textAtFocus = ""

    var body: some View {
        let tab = browser.selectedTab
        HStack(spacing: 6) {
            if !focused.wrappedValue, let url = tab?.url {
                Image(systemName: url.scheme == "https" ? "lock.fill" : "globe")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            TextField("Search or enter website", text: $text, selection: $selection)
                .textFieldStyle(.plain)
                #if os(macOS)
                // Changing alignment as focus arrives drops keyboard focus on macOS.
                // Keep it stable while selecting the full URL.
                .multilineTextAlignment(.center)
                // Let the first tap focus/select the address without also placing the caret.
                .allowsHitTesting(focused.wrappedValue)
                #else
                .multilineTextAlignment(focused.wrappedValue ? .leading : .center)
                #endif
                .font(compact ? .body.weight(.medium) : .callout)
                .focused(focused)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.webSearch)
                #endif
                .submitLabel(.go)
                .onSubmit {
                    browser.open(typed: text)
                    focused.wrappedValue = false
                }
            #if os(iOS)
            if focused.wrappedValue, !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .pointerHover()
                .accessibilityLabel(Text("Clear"))
            }
            #endif
            if let tab, !focused.wrappedValue, tab.url != nil {
                if compact { AgentSparkle(tab: tab) }
                Button {
                    if tab.isLoading { tab.webView.stopLoading() } else { tab.webView.reload() }
                } label: {
                    Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .pointerHover()
                .accessibilityLabel(Text(tab.isLoading ? "Stop" : "Reload"))
            }
        }
        .padding(.horizontal, compact ? 16 : 10)
        .frame(height: compact ? 46 : 36)
        .background {
            if !compact { Capsule().fill(.quaternary.opacity(0.6)) }
        }
        .overlay {
            if compact { BrowserActivityOutline(tab: tab) }
        }
        .contentShape(.capsule)
        .onTapGesture { focused.wrappedValue = true }
        .onChange(of: focused.wrappedValue) { _, isFocused in
            text = display(tab?.url, editing: isFocused)
            textAtFocus = text
            typed = ""
            if isFocused { selection = TextSelection(range: text.startIndex..<text.endIndex) }
        }
        .onChange(of: text) { _, newText in
            guard focused.wrappedValue else { return }
            typed = newText == textAtFocus ? "" : newText
        }
        .onChange(of: tab?.url, initial: true) { _, url in
            if !focused.wrappedValue { text = display(url, editing: false) }
        }
        .onChange(of: browser.selectedTabId) { _, _ in
            #if os(macOS)
            // Toolbar tab buttons do not resign the address field's keyboard focus.
            focused.wrappedValue = false
            #endif
            if !focused.wrappedValue { text = display(browser.selectedTab?.url, editing: false) }
        }
    }

    /// The host while browsing ("github.com"), the whole address while editing.
    private func display(_ url: URL?, editing: Bool) -> String {
        guard let url else { return "" }
        if editing { return url.absoluteString }
        let host = url.host() ?? url.absoluteString
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

// MARK: - Suggestions

/// Pages from the history that match what is being typed; picking one opens it in this tab.
private struct BrowserSuggestions: View {
    @Environment(BrowserModel.self) private var browser
    let typed: String
    let picked: () -> Void

    /// As many rows as fit above the keyboard on the smallest iPhone.
    private static let limit = 6

    var body: some View {
        let suggestions = browser.history.suggestions(for: typed, limit: Self.limit)
        if !suggestions.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(suggestions.enumerated()), id: \.element.url) { index, entry in
                    if index > 0 { Divider().padding(.leading, 46) }
                    Button {
                        AppHaptics.light()
                        browser.open(typed: entry.url.absoluteString)
                        picked()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.title.isEmpty ? Self.address(entry.url) : entry.title)
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(Self.address(entry.url))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 50)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .pointerHover()
                    .accessibilityLabel(Text(entry.title.isEmpty ? Self.address(entry.url) : entry.title))
                    .accessibilityHint(Text(Self.address(entry.url)))
                }
            }
            .padding(.vertical, 4)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .transition(.opacity)
        }
    }

    /// "github.com/happier-dev": the address without its scheme or "www.".
    private static func address(_ url: URL) -> String {
        var text = url.absoluteString
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }
}

// MARK: - Navigation buttons

private struct BrowserBackButton: View {
    @Environment(BrowserModel.self) private var browser

    var body: some View {
        Button { browser.selectedTab?.webView.goBack() } label: { Label("Back", systemImage: "chevron.backward") }
            .disabled(browser.selectedTab?.canGoBack != true)
            .keyboardShortcut("[", modifiers: .command)
            .help("Back")
    }
}

private struct BrowserForwardButton: View {
    @Environment(BrowserModel.self) private var browser

    var body: some View {
        Button { browser.selectedTab?.webView.goForward() } label: { Label("Forward", systemImage: "chevron.forward") }
            .disabled(browser.selectedTab?.canGoForward != true)
            .keyboardShortcut("]", modifiers: .command)
            .help("Forward")
    }
}

#if os(iOS)
// MARK: - iPhone bar

/// The iPhone's bottom bar, pieces of glass that meld: back (and forward, when there is a page
/// to go forward to), the address pill, the tabs and a menu. While typing an address only the pill
/// and Cancel remain, as in Safari.
private struct BrowserPhoneBar: View {
    @Environment(BrowserModel.self) private var browser
    @Environment(\.dismiss) private var dismiss
    let inSheet: Bool
    @FocusState private var addressFocused: Bool
    @State private var typed = ""
    @State private var showingTabs = false
    /// A tab opened from the overview: type its address once the overview has gone.
    @State private var focusAddressAfterTabs = false

    var body: some View {
        VStack(spacing: 8) {
            // Suggestions above the bar while typing, as in Safari.
            if addressFocused {
                BrowserSuggestions(typed: typed) { addressFocused = false }
            }
            bar
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .sheet(isPresented: $showingTabs, onDismiss: {
            guard focusAddressAfterTabs else { return }
            focusAddressAfterTabs = false
            addressFocused = true
        }) {
            BrowserTabOverview { focusAddressAfterTabs = true }
        }
    }

    private var bar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                if !addressFocused {
                    Button {
                        AppHaptics.light()
                        browser.selectedTab?.webView.goBack()
                    } label: {
                        Image(systemName: "chevron.backward")
                            .font(.body.weight(.semibold))
                            .frame(width: 46, height: 46)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .disabled(browser.selectedTab?.canGoBack != true)
                    .opacity(browser.selectedTab?.canGoBack == true ? 1 : 0.35)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassHover()
                    .accessibilityLabel(Text("Back"))
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }

                // Only while there is somewhere to go: the address keeps its room the rest of the time.
                if !addressFocused, browser.selectedTab?.canGoForward == true {
                    Button {
                        AppHaptics.light()
                        browser.selectedTab?.webView.goForward()
                    } label: {
                        Image(systemName: "chevron.forward")
                            .font(.body.weight(.semibold))
                            .frame(width: 46, height: 46)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassHover()
                    .accessibilityLabel(Text("Forward"))
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }

                BrowserAddressField(compact: true, focused: $addressFocused, typed: $typed)
                    .glassEffect(.regular.interactive(), in: .capsule)

                if addressFocused {
                    Button("Cancel") { addressFocused = false }
                        .font(.body.weight(.medium))
                        .padding(.horizontal, 16)
                        .frame(height: 46)
                        .contentShape(.capsule)
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassHover()
                        .transition(.opacity.combined(with: .move(edge: .trailing)))
                } else {
                    tabsButton
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    Menu { menu } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.semibold))
                            .frame(width: 46, height: 46)
                            .contentShape(.circle)
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassHover()
                    .accessibilityLabel(Text("More"))
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
            }
            .animation(.smooth(duration: 0.25), value: addressFocused)
            .animation(.smooth(duration: 0.25), value: browser.selectedTab?.canGoForward)
        }
    }

    /// The tab count, like Safari's; press and hold for New Tab and Close Tab.
    private var tabsButton: some View {
        Button {
            AppHaptics.light()
            showingTabs = true
        } label: {
            // The count rolls when a tab opens, so a link that opened one doesn't go unnoticed.
            Text(browser.tabs.count > 99 ? "∞" : "\(browser.tabs.count)")
                .font(.caption.weight(.bold))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(browser.tabs.count)))
                .animation(.smooth(duration: 0.3), value: browser.tabs.count)
                .minimumScaleFactor(0.7)
                .frame(width: 21, height: 21)
                .overlay { RoundedRectangle(cornerRadius: 5.5).strokeBorder(lineWidth: 1.75) }
                .frame(width: 46, height: 46)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .glassHover()
        .accessibilityLabel(Text("Tabs"))
        .accessibilityValue(Text("\(browser.tabs.count)"))
        .contextMenu {
            Button(action: openNewTab) { Label("New Tab", systemImage: "plus") }
            if let tab = browser.selectedTab {
                Button(role: .destructive) { browser.closeTab(tab.id) } label: { Label("Close Tab", systemImage: "xmark") }
            }
        }
    }

    /// A new tab is for typing an address, so the keyboard comes up with it.
    private func openNewTab() {
        browser.newTab()
        addressFocused = true
    }

    @ViewBuilder private var menu: some View {
        let tab = browser.selectedTab
        Section {
            if let tab, let url = tab.url {
                ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                Button { UIPasteboard.general.url = url } label: { Label("Copy Link", systemImage: "link") }
                Button { tab.webView.findInteraction?.presentFindNavigator(showingReplace: false) } label: {
                    Label("Find on Page", systemImage: "doc.text.magnifyingglass")
                }
                // A browser build may itself be the default; avoid reopening this URL in a loop.
                if !BrowserModel.isBrowserRole {
                    Button { BrowserModel.openInDefaultBrowser(url) } label: {
                        Label("Open in Default Browser", systemImage: "arrow.up.forward.app")
                    }
                }
            }
        }
        Section {
            Button(action: openNewTab) { Label("New Tab", systemImage: "plus") }
            if let tab {
                Button(role: .destructive) { browser.closeTab(tab.id) } label: { Label("Close Tab", systemImage: "xmark") }
            }
        }
        if inSheet {
            Section {
                Button { dismiss() } label: { Label("Done", systemImage: "checkmark") }
            }
        }
    }
}

// MARK: - Tab overview (iPhone)

/// Every tab as a card, like Safari's tab overview: the user's own tabs first, then each session's
/// under its name. Tap a card to show it; its ✕ closes it.
private struct BrowserTabOverview: View {
    @Environment(BrowserModel.self) private var browser
    @Environment(\.dismiss) private var dismiss
    /// Called when the user opens a new tab from here, before the overview goes away.
    let onNewTab: () -> Void
    @State private var snapshots: [String: UIImage] = [:]

    private struct TabGroup: Identifiable {
        let id: String
        let sessionId: String?
        let tabs: [BrowserTab]
    }

    private var groups: [TabGroup] {
        var result: [TabGroup] = []
        let own = browser.tabs.filter { $0.sessionId == nil }
        if !own.isEmpty { result.append(TabGroup(id: "user", sessionId: nil, tabs: own)) }
        var sessionOrder: [String] = []
        for tab in browser.tabs { if let id = tab.sessionId, !sessionOrder.contains(id) { sessionOrder.append(id) } }
        for id in sessionOrder {
            result.append(TabGroup(id: id, sessionId: id, tabs: browser.tabs.filter { $0.sessionId == id }))
        }
        return result
    }

    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    if browser.tabs.isEmpty {
                        ContentUnavailableView("No Tabs", systemImage: "square.on.square",
                                               description: Text("Open a new tab to start browsing."))
                            .padding(.top, 80)
                    }
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 10) {
                                if let sessionId = group.sessionId {
                                    HStack(spacing: 7) {
                                        Circle()
                                            .fill(browser.sessionColor(sessionId) ?? Color.secondary.opacity(0.6))
                                            .frame(width: 8, height: 8)
                                        Text(browser.sessionTitle(sessionId))
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 2)
                                }
                                LazyVGrid(columns: columns, spacing: 16) {
                                    ForEach(group.tabs) { tab in
                                        BrowserTabCard(
                                            tab: tab,
                                            title: browser.tabTitle(tab),
                                            selected: tab.id == browser.selectedTab?.id,
                                            snapshot: snapshots[tab.id],
                                            select: {
                                                browser.selectedTabId = tab.id
                                                dismiss()
                                            },
                                            close: {
                                                withAnimation(.smooth(duration: 0.25)) { browser.closeTab(tab.id) }
                                            }
                                        )
                                        .id(tab.id)
                                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                                    }
                                }
                            }
                        }
                    }
                    .padding(16)
                }
                .onAppear {
                    if let id = browser.selectedTab?.id { proxy.scrollTo(id, anchor: .center) }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(Text("\(browser.tabs.count) Tabs"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        browser.newTab()
                        onNewTab()
                        dismiss()
                    } label: {
                        Label("New Tab", systemImage: "plus")
                    }
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .task { await captureSnapshots() }
    }

    /// Small pictures of each page, taken when the overview opens; the shown tab first.
    private func captureSnapshots() async {
        let shownId = browser.selectedTab?.id
        let ordered = browser.tabs.filter { $0.id == shownId } + browser.tabs.filter { $0.id != shownId }
        for tab in ordered where tab.url != nil {
            let configuration = WKSnapshotConfiguration()
            configuration.snapshotWidth = 360
            if let image = try? await tab.webView.takeSnapshot(configuration: configuration) {
                snapshots[tab.id] = image
            }
        }
    }
}

private struct BrowserTabCard: View {
    let tab: BrowserTab
    let title: String
    let selected: Bool
    let snapshot: UIImage?
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 7) {
            Color.clear
                .aspectRatio(0.75, contentMode: .fit)
                .overlay(alignment: .top) {
                    if let snapshot {
                        Image(uiImage: snapshot)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ZStack {
                            Color(uiColor: .secondarySystemGroupedBackground)
                            Image(systemName: tab.url == nil ? "plus" : "globe")
                                .font(.title2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .clipShape(.rect(cornerRadius: 18))
                .overlay {
                    RoundedRectangle(cornerRadius: 18)
                        .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: selected ? 3 : 0.5)
                }
                .overlay(alignment: .topTrailing) {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(.regularMaterial, in: .circle)
                            .frame(width: 44, height: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .pointerHover()
                    .accessibilityLabel(Text("Close Tab"))
                }
                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
            HStack(spacing: 5) {
                BrowserTabMark(tab: tab)
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .lineLimit(1)
                AgentSparkle(tab: tab)
            }
            .padding(.horizontal, 4)
        }
        .contentShape(.rect)
        .onTapGesture(perform: select)
        .pointerHoverRow(cornerRadius: 14)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { select() }
        .accessibilityAction(named: Text("Close Tab")) { close() }
        .contextMenu {
            Button(role: .destructive, action: close) { Label("Close Tab", systemImage: "xmark") }
        }
    }
}

#endif

// MARK: - Tab strip (Mac, iPad)

/// Safari-style tabs sharing the width; a session's tab carries its name, color and ✨.
private struct BrowserTabStrip: View {
    @Environment(BrowserModel.self) private var browser

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        ForEach(browser.tabs) { tab in
                            BrowserTabItem(tab: tab, selected: tab.id == browser.selectedTab?.id)
                                .frame(width: max(150, (geometry.size.width - CGFloat(max(0, browser.tabs.count - 1)) * 3)
                                                  / CGFloat(max(1, browser.tabs.count))))
                                .id(tab.id)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onChange(of: browser.selectedTab?.id, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
        .padding(3)
        .frame(height: 38)
        .glassEffect(.regular, in: .capsule)
    }
}

private struct BrowserTabItem: View {
    @Environment(BrowserModel.self) private var browser
    let tab: BrowserTab
    let selected: Bool
    @State private var hovering = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 6) {
            Button { browser.closeTab(tab.id) } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .pointerHover()
            .opacity(hovering || selected ? 1 : 0)
            .allowsHitTesting(hovering || selected)
            .accessibilityHidden(!hovering && !selected)
            .accessibilityLabel(Text("Close Tab"))
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                BrowserTabMark(tab: tab)
                Text(browser.tabTitle(tab))
                    .font(.callout.weight(selected ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
            AgentSparkle(tab: tab)
                .frame(width: 16)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: 32)
        .background {
            Capsule()
                .fill(Color.primary.opacity(selected ? 0.13 : hovering ? 0.08 : 0.035))
                .shadow(color: .black.opacity(selected ? 0.12 : 0), radius: 2, y: 1)
        }
        // Every tab has a stable boundary, including inactive tabs, as in Safari's grouped bar.
        .overlay {
            Capsule().strokeBorder(Color.primary.opacity(contrast == .increased ? 0.5 : selected ? 0.28 : 0.16), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .overlay { BrowserActivityOutline(tab: tab) }
        .contentShape(.capsule)
        .onTapGesture { browser.selectedTabId = tab.id }
        .pointerHoverRow(cornerRadius: 16)
        .onHover { hovering = $0 }
        .help(tab.sessionId == nil ? tab.pageTitle : "\(browser.tabTitle(tab)) — \(tab.pageTitle)")
        .contextMenu {
            Button("Close Tab", role: .destructive) { browser.closeTab(tab.id) }
        }
        .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// A session tab's folder color (or a neutral dot); a globe for the user's own tabs.
private struct BrowserTabMark: View {
    @Environment(BrowserModel.self) private var browser
    let tab: BrowserTab

    var body: some View {
        if let sessionId = tab.sessionId {
            Circle()
                .fill(browser.sessionColor(sessionId) ?? Color.secondary.opacity(0.6))
                .frame(width: 8, height: 8)
        } else {
            Image(systemName: "globe")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// A subtle activity tint on the tab (or the phone's address bar).
/// The timeline lives in the decoration so animation never replaces the web view or its focus.
/// It wakes only when the agent's activity ends, never on a running clock.
private struct BrowserActivityOutline: View {
    let tab: BrowserTab?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.explicit([tab?.agentActiveUntil].compactMap { $0 })) { context in
            if let until = tab?.agentActiveUntil, until > context.date {
                if reduceMotion {
                    outline(strength: 0.7)
                } else {
                    PhaseAnimator([0.5, 0.85]) { strength in
                        outline(strength: strength)
                    } animation: { _ in
                        .easeInOut(duration: 2.4)
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func outline(strength: Double) -> some View {
        Capsule()
            .fill(Color.blue.opacity(0.03 * strength))
            .overlay {
                Capsule().strokeBorder(Color.blue.opacity(0.35 * strength), lineWidth: 1)
            }
    }
}

/// ✨ while an agent has used this tab in the last seconds; never blocks anything. Like the
/// outline, it re-renders only when that activity ends.
struct AgentSparkle: View {
    let tab: BrowserTab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.explicit([tab.agentActiveUntil].compactMap { $0 })) { context in
            if let until = tab.agentActiveUntil, until > context.date {
                Image(systemName: "sparkles")
                    .font(.caption)
                    .foregroundStyle(.blue.opacity(0.8))
                    .symbolEffect(.pulse, options: .speed(0.6), isActive: !reduceMotion)
                    .help("An agent is using this tab")
                    .accessibilityLabel(Text("An agent is using this tab"))
                    .transition(.opacity)
            }
        }
    }
}

// MARK: - Web view host

/// Shows a tab's web view; when the view goes away the web view returns to the off-screen host.
#if os(macOS)
struct BrowserWebView: NSViewRepresentable {
    let tab: BrowserTab
    @Environment(BrowserModel.self) private var browser

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let webView = tab.webView
        browser.tabDisplayed(tab.id, true)
        guard webView.superview !== view else { return }
        webView.removeFromSuperview()
        webView.frame = view.bounds
        webView.autoresizingMask = [.width, .height]
        view.addSubview(webView)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.release(from: view)
    }

    func makeCoordinator() -> Coordinator { Coordinator(tab: tab, browser: browser) }

    @MainActor final class Coordinator {
        let tab: BrowserTab
        weak var browser: BrowserModel?
        init(tab: BrowserTab, browser: BrowserModel) {
            self.tab = tab
            self.browser = browser
        }
        /// Only when this view still holds it: a newer view of the same tab may already show it.
        func release(from view: AnyObject) {
            guard tab.webView.superview === view else { return }
            browser?.park(tab)
            browser?.tabDisplayed(tab.id, false)
        }
    }
}
#else
struct BrowserWebView: UIViewRepresentable {
    let tab: BrowserTab
    @Environment(BrowserModel.self) private var browser

    func makeUIView(context: Context) -> UIView { UIView() }

    func updateUIView(_ view: UIView, context: Context) {
        browser.tabDisplayed(tab.id, true)
        let webView = tab.webView
        guard webView.superview !== view else { return }
        webView.removeFromSuperview()
        webView.frame = view.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(webView)
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.release(from: view)
    }

    func makeCoordinator() -> Coordinator { Coordinator(tab: tab, browser: browser) }

    @MainActor final class Coordinator {
        let tab: BrowserTab
        weak var browser: BrowserModel?
        init(tab: BrowserTab, browser: BrowserModel) {
            self.tab = tab
            self.browser = browser
        }
        /// Only when this view still holds it: a newer view of the same tab may already show it.
        func release(from view: AnyObject) {
            guard tab.webView.superview === view else { return }
            browser?.park(tab)
            browser?.tabDisplayed(tab.id, false)
        }
    }
}
#endif

// MARK: - Window and presentation

/// The browser's own window (Mac, iPad); one shared window, reopened rather than duplicated.
struct BrowserWindow: View {
    static let id = "browser"
    /// The only value the window group is opened with, so it never makes a second browser window.
    static let value = "main"

    @Environment(HappierStore.self) private var store

    var body: some View {
        Group {
            #if os(macOS)
            BrowserView()
                .frame(minWidth: 560, minHeight: 420)
            #else
            NavigationStack { BrowserView() }
            #endif
        }
        // A browser window restored on launch without the main one still needs the store started.
        .task { store.restore() }
        .modifier(BrowserReadiness())
    }
}

/// Once the store is signed in, the browser serves agents (relay slots) and watches sessions to
/// close their tabs when they end; from whichever window comes up first.
struct BrowserReadiness: ViewModifier {
    @Environment(HappierStore.self) private var store
    @Environment(BrowserModel.self) private var browser

    func body(content: Content) -> some View {
        content.task(id: store.phase == .ready) {
            guard store.phase == .ready else { return }
            browser.updateSlots()
            browser.startWatchingSessions()
        }
    }
}

/// The iPhone shows the browser as a sheet owned by whoever opened it.
struct BrowserSheet: ViewModifier {
    @Binding var shown: Bool

    func body(content: Content) -> some View {
        content.sheet(isPresented: $shown) { NavigationStack { BrowserView(inSheet: true) } }
    }
}

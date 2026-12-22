// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftData
import SwiftUI
import UIKit

/// The one window, opening on a new chat. Past chats and Settings are in a side panel: a sidebar
/// column on iPad, a drawer that slides over the chat on iPhone.
struct RootView: View {
    @Environment(\.modelContext) private var context
    @Environment(Engine.self) private var engine
    @Environment(ModelStore.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.openWindow) private var openWindow
    @Query(sort: \Conversation.lastActive, order: .reverse) private var conversations: [Conversation]
    @State private var selection: Conversation?
    @State private var started = false
    @State private var sheet: Sheet?
    @State private var settingsPath: [SettingsPage] = []
    @State private var columns = NavigationSplitViewVisibility.all
    /// iPad: the sidebar column has left the window, at the end of its hide animation: only then
    /// does the chat show its own sidebar button (`splitView`).
    @State private var sidebarGone = false
    #if targetEnvironment(macCatalyst)
    /// The Mac's title bar, a toolbar of our own (`MacTitleBar`).
    @State private var titleBar = MacTitleBar()
    /// The sidebar column's width, where the chat's title starts from while it shows.
    @State private var sidebarWidth: CGFloat = 270
    #endif
    /// iPhone: whether the side panel is out, and how far a drag has moved it. The drag is plain
    /// state, not `@GestureState`: that snaps back to 0 the instant the finger lifts, so the panel
    /// jumped shut for a frame before animating open. It's put back to 0 in the same animation that
    /// opens or closes the panel, which then carries on from where the finger left it.
    @State private var drawerOpen = false
    @State private var drawerDrag: CGFloat = 0
    /// Whether a drag is under way: to settle the panel when one is cancelled without ending.
    @GestureState private var drawerDragging = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    /// What the sidebar shows while a query is typed, computed off the main actor in `search`.
    @State private var results: [ChatSearch.Result] = []
    /// The query `results` are for: "No results" waits until the current one has run.
    @State private var resultsFor: SearchKey?
    @State private var renaming: Conversation?
    @State private var renameText = ""
    @State private var deleting: Conversation?
    /// The chat last asked to scroll to a search match (`ChatJump`), to clear a request nobody took.
    @State private var jumpRequested: PersistentIdentifier?
    /// The welcome is shown once, to someone with no model yet.
    @AppStorage("setup.welcomed") private var welcomed = false
    /// A Mac being paired from its QR code.
    @State private var pairing: PairOffer?

    enum Sheet: String, Identifiable {
        case settings, welcome
        var id: String { rawValue }
    }

    private func showSettings(_ page: SettingsPage? = nil) {
        #if targetEnvironment(macCatalyst)
        SettingsWindow.shared.show(page, open: openWindow)
        #else
        settingsPath = page.map { [$0] } ?? []
        sheet = .settings
        #endif
    }

    /// The chats the side panel lists: an empty chat is just the new-chat page, not history.
    private var history: [Conversation] { conversations.filter { !$0.messages.isEmpty } }
    private var sections: [ChatSection] { ChatSection.group(history) }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { !trimmedQuery.isEmpty }
    private var isWide: Bool { sizeClass == .regular }

    var body: some View {
        Group {
            if isWide { splitView } else { drawerLayout }
        }
        .onChange(of: sheet) { _, shown in
            // The message box keeps focus behind a sheet, and its keyboard would cover the sheet.
            if shown != nil { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        }
        .sheet(item: $sheet) { content(for: $0) }
        .sheet(item: $pairing) { PairingSheet(offer: $0, mac: engine.mac, asksFirst: true).id($0.id) }
        .alert("Rename Chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $renameText)
            Button("Rename") { rename() }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Delete “\(deleting?.title ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { c in
            Button("Delete Chat", role: .destructive) { withAnimation { delete(c) } }
        } message: { _ in
            Text("This can't be undone.")
        }
        .environment(\.showModel, OpenSheetAction { showSettings(.models) })
        .environment(\.showSettings, OpenSheetAction { showSettings() })
        .environment(\.showLibrary, OpenSheetAction { showSettings(.library) })
        .environment(\.openChat, OpenChatAction { selection = $0 })
        .environment(\.renameChat, OpenChatAction { startRename($0) })
        .focusedSceneValue(\.sceneActions, sceneActions)
        .onAppear(perform: start)
        #if targetEnvironment(macCatalyst)
        .onChange(of: selection?.title, initial: true) { _, title in MacWindow.configure(title: title) }
        #endif
        .task(id: searchKey) { await search(searchKey) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            SearchIndex.shared.clear()
        }
        .onChange(of: selection) { _, c in
            if let requested = jumpRequested, requested != c?.persistentModelID {
                ChatJump.shared.clear(for: requested)  // a jump nobody took shouldn't fire on a later visit
                jumpRequested = nil
            }
        }
        .onChange(of: conversations) {
            // Don't keep showing a chat that's gone.
            if let s = selection, s.isDeleted || s.modelContext == nil || !conversations.contains(s) {
                newChat(excluding: s)
            }
        }
        // The Mac's pairing code, scanned with the camera, opens `lantern://pair`.
        .onOpenURL { openLink($0) }
        .task {
            // Only once a Mac is paired: looking for one would otherwise ask for local network
            // access at launch. It doesn't hold anything up.
            if MacLink.isConfigured, engine.mac.route == .unknown { await engine.mac.resolve() }
        }
        .task {
            // Short titles for chats that still have their question as the title, after launch settles.
            try? await Task.sleep(for: .seconds(3))
            ChatTitler.shared.backfill(conversations)
        }
    }

    @ViewBuilder private func content(for shown: Sheet) -> some View {
        switch shown {
        case .settings:
            // The Mac: never a sheet, Settings has a window of its own (`SettingsWindow`).
            SettingsStack(path: $settingsPath).presentationSizing(.page)
        case .welcome:
            ModelSetupView().presentationSizing(.page)
        }
    }

    /// iPad and Mac: the side panel as a column, which can be hidden.
    ///
    /// The Mac's title bar is a toolbar of our own (`MacTitleBar`), not the one UIKit builds from
    /// the columns' bars: that one is rebuilt each time the sidebar hides or shows, so a sidebar
    /// button in it was always two (the sidebar's, then the chat's) and flashed with every click.
    /// Ours never changes: the sidebar button right after the window's buttons, the same view in
    /// both states, and New Chat at the far right. The chat's title is drawn over the title bar
    /// (`MacTitleBar.Title`): `Chrome.sideInset` from the sidebar's edge, or after the sidebar
    /// button with it hidden, moving with the sidebar. The columns' own bars are hidden; the
    /// sidebar draws its search field itself.
    ///
    /// The iPad: the sidebar's header has Hide Sidebar; the chat's bar gets Show Sidebar only once
    /// the sidebar column has gone (`sidebarGone`), so the two never show together. New Chat is
    /// the chat's one trailing item, at the far right whether the sidebar shows or not.
    private var splitView: some View {
        #if targetEnvironment(macCatalyst)
        NavigationSplitView(columnVisibility: $columns) {
            macSidebar
                .toolbar(removing: .sidebarToggle)
                .toolbar(.hidden, for: .navigationBar)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if $0 > 0 { sidebarWidth = $0 } }
                .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 400)
        } detail: {
            chat
                .toolbar(.hidden, for: .navigationBar)
        }
        .overlay { MacTitleBar.Title(title: selection?.title ?? "", sidebarWidth: columns == .detailOnly ? nil : sidebarWidth) }
        .background(MacTitleBar.Host(bar: titleBar))
        .background { if let selection { MacModelItem(conversation: selection, bar: titleBar) } }
        .onAppear {
            titleBar.toggleSidebar = { toggleSidebar() }
            titleBar.newChat = { newChat() }
        }
        #else
        NavigationSplitView(columnVisibility: $columns) {
            sidebar
                .background(InWindow { sidebarGone = !$0 })
        } detail: {
            chat
                // The title after the leading items (the sidebar button).
                .toolbarRole(.editor)
                .toolbar {
                    // New Chat at the far right, always, the model button to its left.
                    if let selection {
                        ToolbarItem(placement: .topBarTrailing) {
                            ModelButton(conversation: selection).id(selection.persistentModelID)
                        }
                    }
                    if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
                    ToolbarItem(placement: .topBarTrailing) { newChatButton }
                    // Hidden, the chat's leading items are the sidebar button, then its title.
                    // Only once the sidebar has gone, with its own button: while it slides away
                    // both would show. Shown again, this one goes at once.
                    if columns == .detailOnly && sidebarGone {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Show Sidebar", systemImage: "sidebar.left") { toggleSidebar() }
                        }
                    }
                }
        }
        #endif
    }

    @ViewBuilder
    private var chat: some View {
        if let selection {
            ChatScreen(conversation: selection, isPhone: !isWide).id(selection.persistentModelID)
        }
    }

    /// New Chat, the chat's trailing toolbar item on iPhone and iPad (the Mac's is `MacTitleBar`'s).
    /// Nothing to do on the new-chat page itself.
    private var newChatButton: some View {
        Button("New Chat", systemImage: "square.and.pencil") { newChat() }
            .disabled(selection?.messages.isEmpty ?? false)
            .help("New Chat (⌘N)")
    }

    // MARK: - iPhone side panel

    private static let drawerMaxWidth: CGFloat = 318
    /// The panel floats: this far from the screen's edges, its corners inside the screen's.
    private static let drawerInset: CGFloat = 8
    private static let drawerShape = RoundedRectangle(cornerRadius: 38, style: .continuous)

    /// iPhone: the chat fills the screen; the side panel slides over it from the left (the button
    /// at the top left, or a swipe in from the left edge) and goes away with a tap or swipe on the
    /// dimmed chat, or on choosing a chat.
    private var drawerLayout: some View {
        GeometryReader { geo in
            // The panel and the inset beside it.
            let width = min(geo.size.width * 0.85, Self.drawerMaxWidth) + Self.drawerInset
            let shown = drawerOpen ? max(0, width + min(0, drawerDrag)) : min(width, max(0, drawerDrag))
            ZStack(alignment: .leading) {
                NavigationStack {
                    chat.toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Chats and Settings", systemImage: "sidebar.left") { setDrawer(true) }
                                .overlay(alignment: .topTrailing) { if needsAttention { attentionBadge } }
                        }
                        // At the far right, as on the iPad and the Mac.
                        ToolbarItem(placement: .topBarTrailing) { newChatButton }
                    }
                }
                .accessibilityHidden(drawerOpen)
                // Swipe in from the left edge to open.
                .overlay(alignment: .leading) {
                    if !drawerOpen {
                        Color.clear
                            .frame(width: 20)
                            .contentShape(.rect)
                            .gesture(drawerGesture(width: width))
                    }
                }

                // Darker in dark mode, where the chat behind is already near black.
                Color.black
                    .opacity((colorScheme == .dark ? 0.5 : 0.3) * shown / width)
                    .ignoresSafeArea()
                    .allowsHitTesting(drawerOpen)
                    .onTapGesture { setDrawer(false) }
                    .gesture(drawerGesture(width: width))
                    .accessibilityHidden(true)

                // A surface of its own floating over the chat: the elevated background (dark grey
                // in dark mode, not the chat's black), a hairline edge, and a shadow that reads on
                // both. It runs under the status bar and the home indicator; its rows don't.
                sidebar
                    // Clear of the panel's corners on a screen with no home indicator.
                    .padding(.bottom, geo.safeAreaInsets.bottom == 0 ? 2 * Self.drawerInset : 0)
                    .frame(width: width - Self.drawerInset)
                    .background { Self.drawerShape.fill(Color(.drawerBackground)).padding(.vertical, Self.drawerInset).ignoresSafeArea() }
                    .mask { Self.drawerShape.padding(.vertical, Self.drawerInset).ignoresSafeArea() }
                    .overlay {
                        Self.drawerShape
                            .strokeBorder(Color(.separator), lineWidth: 1 / displayScale)
                            .padding(.vertical, Self.drawerInset)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(shown > 0 ? (colorScheme == .dark ? 0.6 : 0.18) : 0), radius: 24, x: 4)
                    .padding(.leading, Self.drawerInset)
                    .offset(x: shown - width)
                    .accessibilityHidden(!drawerOpen)
                    .accessibilityAddTraits(.isModal)
                    .accessibilityAction(.escape) { setDrawer(false) }
            }
            // A drag the system cancelled (no `onEnded`) goes back to where it started.
            .onChange(of: drawerDragging) { _, dragging in
                if !dragging, drawerDrag != 0 { setDrawer(drawerOpen) }
            }
        }
    }

    /// Opening drags right from the edge, closing drags left over the chat; past a third of the
    /// panel (or a flick) it goes the rest of the way.
    private func drawerGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 10)
            .updating($drawerDragging) { _, dragging, _ in dragging = true }
            .onChanged { drawerDrag = $0.translation.width }
            .onEnded { value in
                let moved = value.predictedEndTranslation.width
                let flip = drawerOpen ? moved < -width / 3 : moved > width / 3
                setDrawer(flip ? !drawerOpen : drawerOpen)
            }
    }

    private func setDrawer(_ open: Bool) {
        // The message box's keyboard would sit over the panel.
        if open { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .snappy(duration: 0.3)) {
            drawerOpen = open
            drawerDrag = 0
        }
        if !open { searchFocused = false }
    }

    /// Settings needs a look only when the picked model can't answer or this build is about to
    /// stop launching.
    private var needsAttention: Bool {
        (ModelSelection.shared.mode.isOnDevice && !store.isReady) || BuildExpiry.isSoon
    }

    private var attentionBadge: some View {
        Image(systemName: "exclamationmark.circle.fill")
            .font(.caption2)
            .foregroundStyle(.black, .orange)  // white on orange is about 2:1
            .offset(x: 4, y: -4)
            .accessibilityHidden(true)
    }

    // MARK: - Sidebar

    /// The side panel: "Chats" and search at the top, the chats as plain rows (the open one
    /// highlighted), Settings at the bottom. The same view is the iPad's sidebar column
    /// and the iPhone's drawer; neither has a navigation bar of its own.
    private var sidebar: some View {
        // Buttons, not list selection: the panel's own highlight, the same on iPhone and iPad, and
        // a tap on the chat already open still closes the drawer.
        List {
            if isSearching {
                searchResults
            } else {
                chatSections
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
        .scrollDismissesKeyboard(.immediately)
        .modifier(TopBar { sidebarHeader })
        .modifier(BottomBar { sidebarButtons })
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(removing: .sidebarToggle)
        .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 380)
        .overlay { sidebarEmpty }
    }

    @ViewBuilder private var sidebarEmpty: some View {
        if history.isEmpty, !isSearching {
            ContentUnavailableView {
                Label("No Chats Yet", systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text("Your chats show up here. They stay on your devices, synced through iCloud if it's on.")
            }
        } else if isSearching, resultsFor == searchKey, results.isEmpty {
            ContentUnavailableView.search(text: trimmedQuery)
        }
    }

    #if targetEnvironment(macCatalyst)
    /// The Mac's sidebar is the system's: a sidebar list with its own selection, the search field
    /// at its top. Settings is in the app menu; the sidebar button and New Chat are in the title
    /// bar (`MacTitleBar`).
    private var macSidebar: some View {
        let byID = Dictionary(conversations.map { ($0.persistentModelID, $0) }, uniquingKeysWith: { a, _ in a })
        let picked = Binding<Conversation?>(
            get: { selection },
            set: { c in
                guard let c else { return }  // a click on nothing keeps the chat open
                if isSearching, let r = results.first(where: { $0.id == c.persistentModelID }) { requestJump(to: r) }
                selection = c
            })
        return List(selection: picked) {
            if isSearching {
                ForEach(results) { r in
                    if let c = byID[r.id] {
                        SearchResultRow(result: r).padding(.vertical, 2).tag(c).contextMenu { chatMenu(c) }
                    }
                }
            } else {
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.chats) { c in
                            ChatRow(conversation: c, answering: engine.running == c.persistentModelID)
                                .foregroundStyle(Color(.label))
                                .tag(c)
                                .contextMenu { chatMenu(c) }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .environment(\.defaultMinListRowHeight, 32)
        // The search field the sidebar's bar had: that bar is gone with UIKit's title bar
        // (`MacTitleBar`), which drew the bar's row into the toolbar.
        .safeAreaInset(edge: .top, spacing: 0) { macSearchField }
        .overlay { sidebarEmpty }
    }

    /// The sidebar's search field, as the system drew it there: a glass capsule under the title bar.
    private var macSearchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").fontWeight(.medium).foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search", text: $query, prompt: Text("Search").fontWeight(.medium))
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .onKeyPress(.escape) {
                    query = ""
                    searchFocused = false
                    return .handled
                }
            if !query.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12.5)
        .frame(height: 36)
        .modifier(SearchGlass())
        .padding(.horizontal, 8)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }
    #endif

    @ViewBuilder private func chatMenu(_ c: Conversation) -> some View {
        Button("Rename", systemImage: "pencil") { startRename(c) }
        Button("Delete", systemImage: "trash", role: .destructive) { deleting = c }
    }

    /// "Chats", the button that hides the panel, and the search field. (New Chat is
    /// the chat's, at its top right.)
    private var sidebarHeader: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Text("Chats").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { toggleSidebar() } label: {
                    Image(systemName: "sidebar.left").font(.body.weight(.medium)).frame(width: 44, height: 44).contentShape(.circle)
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel(isWide ? "Hide Sidebar" : "Close")
            }
            .frame(minHeight: 44)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search", text: $query)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                if !query.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(Color(.tertiarySystemFill), in: .capsule)
            .padding(.horizontal, -12)
        }
        .padding(.leading, 24)
        .padding(.trailing, 24)
        .padding(.top, isWide ? 4 : 8)
        .padding(.bottom, 8)
    }

    /// Settings, a plain row at the bottom (badged when it needs a look).
    private var sidebarButtons: some View {
        Button { showSettings() } label: {
            HStack(spacing: 10) {
                Image(systemName: "gearshape")
                    .overlay(alignment: .topTrailing) { if needsAttention { attentionBadge } }
                Text("Settings")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(SidebarRowStyle(selected: false))
        .modifier(FloatingRow())
        .accessibilityLabel(needsAttention ? "Settings, needs attention" : "Settings")
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// The chats by date. The dates are plain rows rather than section headers, which a plain
    /// list pins to the top with a bar behind them.
    private var chatSections: some View {
        ForEach(Array(sections.enumerated()), id: \.element.id) { i, section in
            Text(section.title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.quietLabel)
                .accessibilityAddTraits(.isHeader)
                .listRowInsets(EdgeInsets(top: i == 0 ? 6 : 16, leading: 24, bottom: 4, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            ForEach(section.chats) { c in
                chatButton(c) { ChatRow(conversation: c, answering: engine.running == c.persistentModelID) }
            }
        }
    }

    /// While a query is typed: chats with a match, title matches first, each showing where it matched.
    private var searchResults: some View {
        let byID = Dictionary(conversations.map { ($0.persistentModelID, $0) }, uniquingKeysWith: { a, _ in a })
        return ForEach(results) { r in
            if let c = byID[r.id] {
                chatButton(c, result: r) { SearchResultRow(result: r) }
            }
        }
    }

    /// A chat in the panel: opens it (at the match, for a search result) and puts the drawer away.
    /// Rename and Delete are the list's swipe actions and the row's menu. The open chat is highlighted.
    private func chatButton(_ c: Conversation, result: ChatSearch.Result? = nil,
                            @ViewBuilder label: () -> some View) -> some View {
        Button {
            if let result { requestJump(to: result) }
            selection = c
            if !isWide { setDrawer(false) }
        } label: {
            label()
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(SidebarRowStyle(selected: selection == c))
        .accessibilityAddTraits(selection == c ? .isSelected : [])
        .contextMenu { chatMenu(c) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Delete", systemImage: "trash", role: .destructive) { deleting = c }
            Button("Rename", systemImage: "pencil") { startRename(c) }.tint(.gray)
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    /// Asks the chat screen showing `r`'s chat to scroll to its match.
    private func requestJump(to r: ChatSearch.Result) {
        if let requested = jumpRequested, requested != r.id { ChatJump.shared.clear(for: requested) }
        guard let hit = r.target else { ChatJump.shared.clear(for: r.id); jumpRequested = nil; return }
        ChatJump.shared.request(.init(conversation: r.id, message: hit.message, version: hit.version, query: trimmedQuery))
        jumpRequested = r.id
    }

    /// What `results` depends on. `revision` changes when a chat is added, removed, renamed, has a
    /// turn start or end, or shows another answer, so results don't go stale while the query
    /// stays the same.
    struct SearchKey: Hashable {
        var query: String
        var revision: Int
    }

    private var searchKey: SearchKey {
        // Only while searching: it reads every chat's messages.
        guard isSearching else { return SearchKey(query: "", revision: 0) }
        var h = Hasher()
        h.combine(conversations.count)
        for c in conversations {
            h.combine(c.lastActive)
            h.combine(c.title)
            for m in c.messages where !m.isUser {
                h.combine(m.id)
                h.combine(m.versionIndex)
            }
        }
        return SearchKey(query: trimmedQuery, revision: h.finalize())
    }

    /// Runs the search for `key` after a short pause for typing, off the main actor.
    private func search(_ key: SearchKey) async {
        guard !key.query.isEmpty else {
            if !results.isEmpty { results = [] }
            if resultsFor != nil { resultsFor = nil }
            SearchIndex.shared.clear()  // folded text of every chat: not kept between searches
            return
        }
        // Typing restarts the task (its id changes), which cancels this sleep: a debounce.
        try? await Task.sleep(for: .milliseconds(180))
        guard !Task.isCancelled else { return }
        let documents = ChatSearch.documents(conversations)
        let found = await ChatSearch.search(documents, query: key.query)
        guard !Task.isCancelled else { return }
        results = found
        resultsFor = key
    }

    private func toggleSidebar() {
        if isWide {
            withAnimation { columns = columns == .detailOnly ? .all : .detailOnly }
        } else {
            setDrawer(!drawerOpen)
        }
    }

    private func find() {
        if isWide {
            withAnimation { columns = .all }
        } else {
            setDrawer(true)
        }
        searchFocused = true
    }

    // MARK: - Chats

    private func start() {
        guard !started else { return }
        started = true
        #if DEBUG
        DebugLaunch.seed(context)
        #endif
        newChat()
        #if targetEnvironment(macCatalyst)
        // A Mac has no model to download here: its bridge runs its models (Settings › Models).
        #if DEBUG
        // `-noBridge`: only the window, for looking at the UI. Nothing registered at login.
        if !DebugLaunch.arguments.contains("-noBridge") { MacServer.shared.resume(engine) }
        #else
        MacServer.shared.resume(engine)
        #endif
        MacUpdater.start()
        #else
        // First run: the welcome, which downloads the model. Once.
        if store.offered.contains(where: store.isDownloaded) || MacLink.isConfigured { welcomed = true }
        if !welcomed {
            welcomed = true
            sheet = .welcome
        }
        #endif
        #if DEBUG
        DebugLaunch.open(in: self.debugHooks)
        #endif
    }

    /// A Mac's pairing link, from the camera or anywhere else: asked about before it's used.
    private func openLink(_ url: URL) {
        guard let offer = PairOffer(url: url) else { return }
        sheet = nil
        DispatchQueue.main.async { pairing = offer }
    }

    /// `excluding`: a chat being deleted, which the query may still list.
    @discardableResult
    private func newChat(excluding: Conversation? = nil) -> Conversation {
        query = ""
        if !isWide, drawerOpen { setDrawer(false) }
        // Reuse an empty chat rather than stacking up empty ones.
        if let empty = conversations.first(where: {
            $0.messages.isEmpty && $0 != excluding && !$0.isDeleted && $0.modelContext != nil
        }) {
            empty.mode = ChatDefaults.mode
            empty.thinking = ChatDefaults.thinking
            empty.webSearch = ChatDefaults.webSearch
            empty.librarySearch = ChatDefaults.library
            // A prompt as it would be written today: the date, and any change to the instructions.
            empty.systemPrompt = Engine.systemPrompt()
            empty.lastActive = .now
            selection = empty
            return empty
        }
        let c = Conversation(mode: ChatDefaults.mode)
        context.insert(c)
        try? context.save()  // a permanent identifier, for `Engine.running`
        selection = c
        return c
    }

    /// What the menu bar can do in this window.
    private var sceneActions: SceneActions {
        SceneActions(
            newChat: { newChat() }, showSettings: { showSettings() }, find: { find() },
            toggleSidebar: { toggleSidebar() }, sidebarVisible: isWide ? columns != .detailOnly : drawerOpen,
            thinking: chatSetting { $0.thinking != .off }, webSearch: chatSetting { $0.webSearch },
            setThinking: { on in changeChat { $0.thinking = on ? .high : .off } },
            setWebSearch: { on in changeChat { $0.webSearch = on } },
            librarySearch: Self.libraryAvailable ? chatSetting({ $0.librarySearch }) : nil,
            setLibrarySearch: { on in changeChat { $0.librarySearch = on } })
    }

    /// Whether the model that answers can look things up in its Mac's library now.
    private static var libraryAvailable: Bool {
        if case .toggle = LibraryInfo.pickerRow(ModelSelection.shared.link) { return true }
        return false
    }

    /// One of the open chat's settings, for the menu bar: nil while it can't change (no chat, or
    /// it's answering).
    private func chatSetting(_ value: (Conversation) -> Bool) -> Bool? {
        guard let selection, engine.running != selection.persistentModelID else { return nil }
        return value(selection)
    }

    /// Changes the open chat's Think First, Search the Web or Search Your Library from the menu bar, as the model
    /// picker does: remembered for new chats, and the model gets ready for the new system turn.
    private func changeChat(_ change: (Conversation) -> Void) {
        guard let selection, engine.running != selection.persistentModelID else { return }
        change(selection)
        ChatDefaults.remember(selection)
        engine.prepare(selection)
    }

    private func startRename(_ c: Conversation) {
        renameText = c.title
        renaming = c
    }

    private func rename() {
        let title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let renaming, !title.isEmpty { renaming.title = title }
        renaming = nil
    }

    /// Deleting the chat on screen goes to a new chat.
    private func delete(_ c: Conversation) {
        if engine.running == c.persistentModelID { engine.stop() }
        engine.forgetState(for: c)  // its saved model state in Caches/kv
        let shown = selection == c
        context.delete(c)
        try? context.save()
        if shown { newChat(excluding: c) }
    }

    #if DEBUG
    /// What `-ui` can open from outside the view (see `DebugLaunch`).
    private var debugHooks: DebugLaunch.Hooks {
        DebugLaunch.Hooks(
            settings: { showSettings($0) },
            sheet: { sheet = $0 },
            sidebar: { if isWide { columns = .all } else { setDrawer(true) } },
            toggleSidebar: { toggleSidebar() },
            search: { query = $0 },
            open: { title in if let c = conversations.first(where: { $0.title == title }) { selection = c } },
            newChat: { newChat() },
            link: { openLink($0) },
            ask: { if let selection { engine.send($0, in: selection) } })
    }
    #endif
}

#if targetEnvironment(macCatalyst)
/// The Mac's title bar: an NSToolbar of our own, set on the window's scene, in place of the one
/// UIKit builds from the columns' navigation bars. UIKit rebuilds that one whenever the sidebar
/// hides or shows: its sidebar button was an item of the sidebar's bar while it showed and of the
/// chat's once hidden, so each click took one button away and put another in its place (a flash).
/// Ours never changes: AppKit's own sidebar button right after the window's buttons, the primary
/// sidebar's tracking separator, a flexible space, the model button (`MacModelItem`) and New Chat
/// at the far right. The model button is a view of ours: its words change, the item doesn't. AppKit keeps the
/// items before the separator where they are as the sidebar hides, so the button is one view, in
/// one place, through both (`-ui sidebarframes`). The window's title isn't drawn: `Title` is.
/// No item is ever disabled or enabled (the 2.1 crash), and the columns' bars stay hidden, as
/// their items would show in the window instead.
@MainActor final class MacTitleBar: NSObject, NSToolbarDelegate {
    let toolbar = NSToolbar(identifier: "lantern.titlebar")
    var toggleSidebar: () -> Void = {}
    var newChat: () -> Void = {}
    var openModel: () -> Void = {}
    private(set) weak var scene: UIWindowScene?
    private static let modelID = NSToolbarItem.Identifier("lantern.model")
    private static let newChatID = NSToolbarItem.Identifier("lantern.newChat")
    private static let identifiers: [NSToolbarItem.Identifier] = [
        .toggleSidebar, .primarySidebarTrackingSeparatorItemIdentifier, .flexibleSpace, modelID, .space, newChatID,
    ]

    override init() {
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
    }

    /// The model button. Dimmed while its chat answers; it and its item are always enabled.
    let modelButton = UIButton(configuration: .plain())
    weak var modelMenu: UIViewController?
    private var look: ModelLook?
    var isAnswering = false {
        didSet {
            modelButton.alpha = isAnswering ? 0.45 : 1
            modelButton.isUserInteractionEnabled = !isAnswering
            if isAnswering { modelButton.accessibilityTraits.insert(.notEnabled) } else { modelButton.accessibilityTraits.remove(.notEnabled) }
        }
    }
    private(set) lazy var modelItem: NSToolbarItem = {
        modelButton.preferredBehavioralStyle = .pad
        modelButton.isPointerInteractionEnabled = false
        modelButton.toolTip = "The model, thinking and search"
        modelButton.accessibilityLabel = "Model"
        modelButton.addAction(UIAction { [weak self] _ in self?.openModel() }, for: .primaryActionTriggered)
        // Its symbols are drawn in the colours of the moment.
        modelButton.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: UIButton, _) in
            if let look = self?.look { self?.show(look) }
        }
        let item = NSUIViewToolbarItem(itemIdentifier: Self.modelID, uiView: modelButton)
        item.label = "Model"
        item.isBordered = true
        item.autovalidates = false
        return item
    }()

    func show(_ look: ModelLook) {
        self.look = look
        let text = NSMutableAttributedString()
        let font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        func symbol(_ name: String, size: CGFloat, color: UIColor) -> NSAttributedString {
            let image = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .semibold))
            return NSAttributedString(attachment: NSTextAttachment(image: (image ?? UIImage()).withTintColor(color, renderingMode: .alwaysOriginal)))
        }
        if look.usesLibrary {
            text.append(symbol("book", size: 11, color: .label))
            text.append(NSAttributedString(string: "  "))
        }
        text.append(NSAttributedString(string: look.name + "  "))
        text.append(symbol("chevron.down", size: 9, color: .quietLabel))
        text.addAttributes([.font: font, .foregroundColor: UIColor.label], range: NSRange(location: 0, length: text.length))
        modelButton.configuration?.attributedTitle = AttributedString(text)
        modelButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        modelButton.accessibilityValue = look.spoken
        modelButton.sizeToFit()
        TitleBarRoom.shared.trailing = modelButton.bounds.width + 72
    }

    func attach(to scene: UIWindowScene) {
        self.scene = scene
        guard let titlebar = scene.titlebar, titlebar.toolbar !== toolbar else { return }
        titlebar.toolbar = toolbar
        titlebar.toolbarStyle = .unified
        titlebar.titleVisibility = .hidden
    }

    /// Where the title's frame starts: with the sidebar shown, `Chrome.sideInset` from its edge
    /// (the text's first stroke half a point further, as when the title was a toolbar item); with
    /// it hidden, after the sidebar button, as far from its glass as it was in the chat's bar.
    static let shownTitleInset: CGFloat = Chrome.sideInset - 0.5
    static let hiddenTitleLeading: CGFloat = 140.5
    /// The title bar's height (a unified toolbar's), whose middle the title is in.
    static let height: CGFloat = 52

    /// The chat's title, drawn in the title bar's height over the window (AppKit draws its own
    /// in its own place and font): `Chrome.sideInset` from the sidebar's edge, or after the
    /// sidebar button with the sidebar hidden. It moves in the same animation as the sidebar.
    struct Title: View {
        let title: String
        /// Nil with the sidebar hidden.
        let sidebarWidth: CGFloat?
        @Environment(\.appearsActive) private var active
        @State private var room = TitleBarRoom.shared

        var body: some View {
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .foregroundStyle(active ? .primary : .tertiary)
                .padding(.leading, sidebarWidth.map { $0 + MacTitleBar.shownTitleInset } ?? MacTitleBar.hiddenTitleLeading)
                // With the sidebar as it hides or shows (UIKit's spring, measured); a resized
                // sidebar moves it at once.
                .animation(.smooth(duration: 0.34), value: sidebarWidth == nil)
                .padding(.trailing, room.trailing + 12)  // clear of the model button and New Chat
                .frame(maxWidth: .infinity, minHeight: MacTitleBar.height, maxHeight: MacTitleBar.height, alignment: .leading)
                .frame(maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)  // the window's title, which the scene still has
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.identifiers }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.identifiers }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if identifier == Self.modelID { return modelItem }
        guard identifier == Self.newChatID else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.image = UIImage(systemName: "square.and.pencil")
        item.label = "New Chat"
        item.toolTip = "New Chat (⌘N)"
        item.isBordered = true
        item.autovalidates = false
        item.target = self
        item.action = #selector(newChat(_:))
        return item
    }

    /// AppKit's sidebar button sends `toggleSidebar:` up the responder chain; it goes to the
    /// column visibility instead, which the sidebar's state follows.
    func toolbarWillAddItem(_ notification: Notification) {
        guard let item = notification.userInfo?["item"] as? NSToolbarItem, item.itemIdentifier == .toggleSidebar else { return }
        item.toolTip = "Show or Hide Sidebar (⌃⌘S)"
        item.autovalidates = false
        item.target = self
        item.action = #selector(toggleSidebar(_:))
    }

    @objc private func toggleSidebar(_ sender: Any?) { toggleSidebar() }
    @objc private func newChat(_ sender: Any?) { newChat() }

    /// Attaches the bar to the scene of the window it's in.
    struct Host: UIViewRepresentable {
        let bar: MacTitleBar

        func makeUIView(context: Context) -> Watcher {
            let view = Watcher()
            view.isUserInteractionEnabled = false
            view.bar = bar
            return view
        }

        func updateUIView(_ view: Watcher, context: Context) { view.bar = bar }

        final class Watcher: UIView {
            var bar: MacTitleBar?
            override func didMoveToWindow() {
                super.didMoveToWindow()
                if let scene = window?.windowScene { bar?.attach(to: scene) }
            }
        }
    }
}

/// How much the title bar's right has (the model button and New Chat), which the title stays
/// clear of.
@Observable final class TitleBarRoom {
    static let shared = TitleBarRoom()
    var trailing: CGFloat = 220
}

/// The Mac's window: a size it can't be shrunk past, and the open chat's title (the Window menu
/// and Mission Control list it by that), which AppKit doesn't draw: `MacTitleBar.Title` does.
enum MacWindow {
    static func configure(title: String?) {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes where scene !== SettingsWindow.shared.scene {
            scene.sizeRestrictions?.minimumSize = CGSize(width: 700, height: 480)
            scene.title = title ?? ""
        }
    }
}
#endif

/// Buttons in a scroll view's own bottom inset (the sidebar's, the comparison's): on iOS 26 a
/// bar with no background of its own, over the scroll view's soft edge effect; the system bar
/// material before.
struct BottomBar<Bar: View>: ViewModifier {
    @ViewBuilder let bar: () -> Bar

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.scrollEdgeEffectStyle(.soft, for: .bottom).safeAreaBar(edge: .bottom) { bar() }
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) { bar().background(.bar) }
        }
    }
}

/// Buttons in a scroll view's top inset (the side panel's header), like `BottomBar`.
struct TopBar<Bar: View>: ViewModifier {
    @ViewBuilder let bar: () -> Bar

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.scrollEdgeEffectStyle(.soft, for: .top).safeAreaBar(edge: .top) { bar() }
        } else {
            content.safeAreaInset(edge: .top, spacing: 0) { bar().background(.bar) }
        }
    }
}

/// Glass behind the side panel's Settings row, which the chats scroll under; before iOS 26 the bar
/// it's in has a background (`BottomBar`).
private struct FloatingRow: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22, style: .continuous))
        } else {
            content
        }
    }
}

/// A chat in the side panel: a rounded highlight in the accent colour when it's the open one, a
/// faint one while pressed or under the pointer.
private struct SidebarRowStyle: ButtonStyle {
    let selected: Bool
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(selected ? AnyShapeStyle(Color.accentColor.opacity(0.18))
                          : configuration.isPressed || hovering ? AnyShapeStyle(Color.primary.opacity(0.07))
                          : AnyShapeStyle(Color.clear))
            }
            .onHover { hovering = $0 }
    }
}

#if targetEnvironment(macCatalyst)
/// The Mac sidebar's search field's capsule: glass on macOS 26, a fill before.
private struct SearchGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular.interactive(), in: .capsule)
        } else {
            content.background(Color(.tertiarySystemFill), in: .capsule)
        }
    }
}
#endif

/// The label of a button filled with the amber accent: black, since white on the amber is about
/// 2.3:1, and secondary when the button is disabled (black on the dimmed fill is about 1.5:1).
struct ProminentLabel: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.foregroundStyle(isEnabled ? AnyShapeStyle(Color.black) : AnyShapeStyle(.secondary))
    }
}

/// A toolbar's confirmation button ("Done"). iOS 26 fills it with the amber accent, so its label
/// is black there (`ProminentLabel`); before, it's the accent's plain bold text.
struct DoneButton: View {
    var title: LocalizedStringKey = "Done"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // Black only on the Mac, where the confirm button is filled amber. On iPhone and iPad
            // it's clear glass, where black was unreadable in dark mode (2.1.6).
            #if targetEnvironment(macCatalyst)
            Text(title).modifier(ProminentLabel())
            #else
            Text(title)
            #endif
        }
    }
}

/// Reports whether its view is in a window, as soon as UIKit adds or removes it: a split view's
/// column leaves the window in the same update as its bar's items (`RootView.sidebarGone`), where
/// `onDisappear` can come a frame later.
private struct InWindow: UIViewRepresentable {
    let changed: (Bool) -> Void

    func makeUIView(context: Context) -> Watcher {
        let view = Watcher()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Watcher, context: Context) { view.changed = changed }

    final class Watcher: UIView {
        var changed: ((Bool) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            changed?(window != nil)
        }
    }
}

extension UIColor {
    /// The iPhone's side panel: white in light mode (over the dimmed chat), the elevated grey in
    /// dark mode, where the chat behind is black.
    static let drawerBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark ? .secondarySystemBackground : .systemBackground
    }
}

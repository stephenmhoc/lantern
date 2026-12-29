// SPDX-License-Identifier: GPL-3.0-or-later

import LlamaKit
import SwiftData
import SwiftUI
import UIKit

/// The one window, opening on a new chat. Past chats and Settings are in the system's sidebar: a
/// column on iPad and the Mac, the screen behind the chat on iPhone.
struct RootView: View {
    @Environment(\.modelContext) private var context
    @Environment(Engine.self) private var engine
    @Environment(ModelStore.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.openWindow) private var openWindow
    @Query(sort: \Conversation.lastActive, order: .reverse) private var conversations: [Conversation]
    @State private var selection: Conversation?
    /// Library or Kept, open in the chat's place (`selection` is still the chat behind it).
    @State private var page: SidebarPage?
    @State private var pagePath: [LibraryStep] = []
    @State private var started = false
    @State private var sheet: Sheet?
    @State private var settingsPath: [SettingsPage] = []
    @State private var columns = NavigationSplitViewVisibility.all
    /// iPhone: which of the two is on screen, the chat or the chats. It opens on the chat.
    @State private var compact = NavigationSplitViewColumn.detail
    #if targetEnvironment(macCatalyst)
    /// The Mac's title bar, a toolbar of our own (`MacTitleBar`).
    @State private var titleBar = MacTitleBar()
    /// The sidebar column's width, where the chat's title starts from while it shows.
    @State private var sidebarWidth: CGFloat = 270
    #endif
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    /// What the sidebar shows while a query is typed, computed off the main actor in `search`.
    @State private var results: [ChatSearch.Result] = []
    /// This device's library articles for the query (iPhone and iPad).
    @State private var articles: [LibraryLookup.Result] = []
    /// The query `results` are for: "No results" waits until the current one has run.
    @State private var resultsFor: SearchKey?
    @State private var renaming: Conversation?
    @State private var renameText = ""
    @State private var deleting: Conversation?
    /// The chat last asked to scroll to a search match (`ChatJump`), to clear a request nobody took.
    @State private var jumpRequested: PersistentIdentifier?
    /// The welcome is shown once, to someone with no model yet.
    @AppStorage("setup.welcomed") private var welcomed = false
    /// The `stateID` of the empty chat this device last made.
    @AppStorage("chat.empty") private var emptyChat = ""
    /// A Mac being paired from its QR code.
    @State private var pairing: PairOffer?

    enum Sheet: Hashable, Identifiable {
        case settings, welcome
        /// A library article found by the sidebar's search.
        case article(ArticleRequest)
        /// One shelf of the library, from the new chat's page on iPhone.
        case shelf(LibraryShelf)
        var id: Self { self }
    }

    private func showSettings(_ page: SettingsPage? = nil) {
        #if targetEnvironment(macCatalyst)
        SettingsWindow.shared.show(page, open: openWindow)
        #else
        settingsPath = page.map { [$0] } ?? []
        sheet = .settings
        #endif
    }

    /// The chats the sidebar lists: an empty chat is just the new-chat page, not history.
    private var history: [Conversation] { conversations.filter { !$0.messages.isEmpty } }
    private var sections: [ChatSection] { ChatSection.group(history) }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { !trimmedQuery.isEmpty }
    private var isWide: Bool { sizeClass == .regular }

    var body: some View {
        splitView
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
        #if targetEnvironment(macCatalyst)
        .modifier(DeleteQuestion(deleting: $deleting, delete: delete))
        #endif
        .environment(\.showModel, OpenSheetAction { showSettings(.models) })
        .environment(\.showSettings, OpenSheetAction { showSettings() })
        .environment(\.showLibrary, OpenSheetAction { showSettings(.library) })
        .environment(\.openChat, OpenChatAction { show($0) })
        .environment(\.renameChat, OpenChatAction { startRename($0) })
        .environment(\.openHome, OpenHomeAction { openHome($0) })
        .focusedSceneValue(\.sceneActions, sceneActions)
        .onAppear(perform: start)
        #if targetEnvironment(macCatalyst)
        .onChange(of: page?.title ?? selection?.title, initial: true) { _, title in MacWindow.configure(title: title) }
        #endif
        .task(id: searchKey) { await search(searchKey) }
        .onChange(of: query) { deleting = nil }  // its row may be gone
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
            engine.forgetStates(except: conversations)
        }
    }

    @ViewBuilder private func content(for shown: Sheet) -> some View {
        switch shown {
        case .settings:
            // The Mac: never a sheet, Settings has a window of its own (`SettingsWindow`).
            SettingsStack(path: $settingsPath).presentationSizing(.page)
        case .welcome:
            ModelSetupView().presentationSizing(.page)
        case .article(let article):
            ArticleReader(article: article, place: .sheet) { sheet = nil }.presentationSizing(.page)
        case .shelf(let shelf):
            ShelfSheet(shelf: shelf, ask: { ask($0) })
        }
    }

    /// The system's split view: the chats and the open chat side by side on iPad and the Mac, one
    /// behind the other on iPhone.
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
    /// The iPad and iPhone have the system's bars, sidebar button and back button. New Chat is the
    /// chat's one trailing item, at the far right whether the sidebar shows or not.
    private var splitView: some View {
        #if targetEnvironment(macCatalyst)
        NavigationSplitView(columnVisibility: $columns) {
            macSidebar
                .toolbar(removing: .sidebarToggle)
                .toolbar(.hidden, for: .navigationBar)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if $0 > 0 { sidebarWidth = $0 } }
                .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 400)
        } detail: {
            if let page {
                pageView(page)
            } else {
                chat
                    .toolbar(.hidden, for: .navigationBar)
            }
        }
        .overlay { MacTitleBar.Title(title: pagePath.last?.title ?? page?.title ?? selection?.title ?? "", sidebarWidth: columns == .detailOnly ? nil : sidebarWidth) }
        .background(MacTitleBar.Host(bar: titleBar))
        .background { if let selection { MacModelItem(conversation: selection, isAway: page != nil, bar: titleBar) } }
        .onAppear {
            titleBar.toggleSidebar = { toggleSidebar() }
            titleBar.newChat = { newChat() }
        }
        #else
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compact) {
            sidebar
        } detail: {
            if let page {
                pageView(page)
            } else {
                chat
                // iPad: the title after the leading items (the sidebar button).
                .toolbarRole(isWide ? .editor : .automatic)
                .toolbar {
                    // New Chat at the far right, always, the model button to its left (on iPhone
                    // it's in the middle, with the chat's title: `ChatBar`).
                    if isWide, let selection {
                        ToolbarItem(placement: .topBarTrailing) {
                            ModelButton(conversation: selection).id(selection.persistentModelID)
                        }
                        if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        // Nothing to do on the new-chat page itself.
                        newChatButton.disabled(selection?.messages.isEmpty ?? false)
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

    private func pageView(_ page: SidebarPage) -> some View {
        SidebarPageView(page: page, path: $pagePath, openAnswer: { openAnswer(in: $0, message: $1, version: $2) }, ask: { ask($0) }, test: testOffline,
                        newChat: isWide ? { newChat() } : nil)
            .id(page)
    }

    private var newChatButton: some View {
        Button("New Chat", systemImage: "square.and.pencil") { newChat() }
            .help("New Chat (⌘N)")
    }

    /// Settings needs a look only when the picked model can't answer or this build is about to
    /// stop launching.
    private var needsAttention: Bool {
        (ModelSelection.shared.mode.isOnDevice && !store.isReady) || BuildExpiry.isSoon
    }

    // MARK: - Sidebar

    /// A row of the sidebar: a page, or a chat.
    private enum Item: Hashable {
        case page(SidebarPage)
        case chat(Conversation)
    }

    /// The list's selection. On iPhone nothing is selected while the chats show, so tapping the
    /// chat you came from opens it again; going back there, or a click on nothing, picks nothing
    /// and keeps the chat.
    private var picked: Binding<Item?> {
        Binding(
            get: { isWide || compact == .detail ? page.map { .page($0) } ?? selection.map { .chat($0) } : nil },
            set: { item in
                switch item {
                case .chat(let c):
                    if isSearching, let r = results.first(where: { $0.id == c.persistentModelID }) { requestJump(to: r) }
                    show(c)
                case .page(let new): show(new)
                case nil: break
                }
            })
    }

    /// The chats, by when they were last used; while a query is typed, those with a match, title
    /// matches first, each showing where it matched.
    private var chatList: some View {
        let byID = Dictionary(conversations.map { ($0.persistentModelID, $0) }, uniquingKeysWith: { a, _ in a })
        return List(selection: picked) {
            if isSearching {
                ForEach(results) { r in
                    if let c = byID[r.id] { row(c) { SearchResultRow(result: r).padding(.vertical, 2) } }
                }
                if !articles.isEmpty {
                    Section("Library") {
                        ForEach(articles, id: \.id) { articleRow($0) }
                    }
                }
            } else {
                Section {
                    #if !targetEnvironment(macCatalyst)
                    GetReadyLabel().tag(Item.page(.ready))
                    #endif
                    pageRow(.library, "books.vertical")
                    pageRow(.kept, "bookmark")
                } footer: {
                    if history.isEmpty {
                        Text("Your chats show up here. They stay on your devices, synced through iCloud if it's on.")
                            .padding(.top, 8)
                    }
                }
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.chats) { c in
                            row(c) {
                                ChatRow(conversation: c, answering: engine.running == c.persistentModelID)
                                    #if targetEnvironment(macCatalyst)
                                    .foregroundStyle(Color(.label))
                                    #endif
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func pageRow(_ page: SidebarPage, _ symbol: String) -> some View {
        Label(page.title, systemImage: symbol).tag(Item.page(page))
    }

    /// An article from this device's library, which opens over the chats.
    private func articleRow(_ article: LibraryLookup.Result) -> some View {
        Button {
            sheet = .article(ArticleRequest(id: article.id, title: article.title, source: article.source))
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(article.title).foregroundStyle(Color(.label)).lineLimit(2)
                    Text(article.source).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            } icon: {
                Image(systemName: "book.closed")
            }
        }
    }

    /// Rename and Delete are the row's swipe actions and its menu.
    private func row(_ c: Conversation, @ViewBuilder label: () -> some View) -> some View {
        label()
            .tag(Item.chat(c))
            .contextMenu { chatMenu(c) }
            #if !targetEnvironment(macCatalyst)
            // On the row, which it points at.
            .modifier(DeleteQuestion(deleting: $deleting, row: c, delete: delete))
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                // Not `.destructive`: that takes the row away at once, and the question with it.
                Button("Delete", systemImage: "trash") { deleting = c }.tint(.red)
                Button("Rename", systemImage: "pencil") { startRename(c) }.tint(.gray)
            }
            #endif
    }

    #if !targetEnvironment(macCatalyst)
    /// Before iOS 26 a toolbar button's badge isn't drawn: the symbol has one.
    private var settingsSymbol: String {
        if #unavailable(iOS 26), needsAttention { return "gear.badge" }
        return "gearshape"
    }

    /// iPhone and iPad: the system's title, search field and buttons. Settings is at the top right;
    /// on iPhone New Chat is at the bottom, by the search field, as in Messages and Notes.
    private var sidebar: some View {
        chatList
            .overlay { sidebarEmpty }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("Lantern")
            .searchable(text: $query)
            .searchFocused($searchFocused)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: settingsSymbol) { showSettings() }
                        .badge(needsAttention ? Text("!") : nil)
                        .accessibilityLabel(needsAttention ? "Settings, needs attention" : "Settings")
                }
                if !isWide {
                    if #available(iOS 26, *) {
                        DefaultToolbarItem(kind: .search, placement: .bottomBar)
                        ToolbarSpacer(.fixed, placement: .bottomBar)
                        ToolbarItem(placement: .bottomBar) { newChatButton }
                    } else {
                        ToolbarItemGroup(placement: .bottomBar) {
                            Spacer()
                            newChatButton
                        }
                    }
                }
            }
    }
    #endif

    @ViewBuilder private var sidebarEmpty: some View {
        if isSearching, resultsFor == searchKey, results.isEmpty, articles.isEmpty {
            ContentUnavailableView.search(text: trimmedQuery)
        }
    }

    #if targetEnvironment(macCatalyst)
    /// The Mac's sidebar is the system's: a sidebar list with its own selection, the search field
    /// at its top. Settings is in the app menu; the sidebar button and New Chat are in the title
    /// bar (`MacTitleBar`).
    private var macSidebar: some View {
        chatList
        .environment(\.defaultMinListRowHeight, 32)
        // The search field the sidebar's bar had: that bar is gone with UIKit's title bar
        // (`MacTitleBar`), which drew the bar's row into the toolbar.
        .safeAreaInset(edge: .top, spacing: 0) { macSearchField }
        .overlay { sidebarEmpty }
    }

    private var macSearchField: some View { MacSearchField(prompt: "Search", text: $query, focused: $searchFocused) }
    #endif

    @ViewBuilder private func chatMenu(_ c: Conversation) -> some View {
        Button("Rename", systemImage: "pencil") { startRename(c) }
        Button("Delete", systemImage: "trash", role: .destructive) { deleting = c }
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
            if !articles.isEmpty { articles = [] }
            if resultsFor != nil { resultsFor = nil }
            SearchIndex.shared.clear()  // folded text of every chat: not kept between searches
            return
        }
        // Typing restarts the task (its id changes), which cancels this sleep: a debounce.
        try? await Task.sleep(for: .milliseconds(180))
        guard !Task.isCancelled else { return }
        let documents = ChatSearch.documents(conversations)
        let found = await ChatSearch.search(documents, query: key.query)
        #if targetEnvironment(macCatalyst)
        let read: [LibraryLookup.Result] = []
        #else
        let read = engine.library.isReady ? await engine.library.local.search(key.query, limit: 8) : []
        #endif
        guard !Task.isCancelled else { return }
        results = found
        articles = read
        resultsFor = key
    }

    private func toggleSidebar() {
        if isWide {
            withAnimation { columns = columns == .detailOnly ? .all : .detailOnly }
        } else {
            compact = compact == .detail ? .sidebar : .detail
        }
    }

    private func find() {
        let shown = isWide ? columns != .detailOnly : compact == .sidebar
        if isWide {
            withAnimation { columns = .all }
        } else {
            compact = .sidebar
        }
        guard !shown else { searchFocused = true; return }
        // The field can't take the keyboard until it's on screen.
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            if sheet == nil, isWide || compact == .sidebar { searchFocused = true }
        }
    }

    /// Opens a chat: on iPhone, over the list.
    private func show(_ c: Conversation) {
        page = nil
        pagePath = []
        selection = c
        compact = .detail
    }

    private func show(_ new: SidebarPage, at path: [LibraryStep] = []) {
        page = new
        pagePath = path
        compact = .detail
    }

    /// What the new chat's page leads to. A shelf there is a sheet on iPhone, so closing it is
    /// back at the question; with the sidebar beside it, the Library's page.
    private func openHome(_ destination: HomeDestination) {
        switch destination {
        case .shelf(let shelf): if isWide { show(.library, at: [.shelf(shelf)]) } else { sheet = .shelf(shelf) }
        case .allKept: show(.kept)
        case .kept(let item):
            switch item.kind {
            case .answer(let chat, let message, let version): openAnswer(in: chat, message: message, version: version)
            case .article(let article): if isWide { show(.kept, at: [.article(article, from: SidebarPage.kept.title)]) } else { sheet = .article(article) }
            }
        }
    }

    /// A kept answer, in its chat: another version than the one shown there is shown.
    private func openAnswer(in chat: Conversation, message: UUID, version: Int?) {
        guard !chat.isDeleted, chat.modelContext != nil else { return }
        if let version, let i = chat.index(of: message),
           engine.running != chat.persistentModelID || i != chat.messages.count - 1 {
            chat.messages[i].showVersion(version)
            try? context.save()
        }
        ChatJump.shared.request(.init(conversation: chat.persistentModelID, message: message, version: nil, query: ""))
        jumpRequested = chat.persistentModelID
        show(chat)
    }

    /// Asks in a new chat, from a page's search.
    private func ask(_ text: String) {
        guard !engine.isBusy else { return }
        engine.send(text, in: newChat())
    }

    /// Get Ready's question: with the library, whatever new chats start with, and not the web.
    private func testOffline(_ question: String) {
        #if !targetEnvironment(macCatalyst)
        guard !engine.isBusy else { return }
        let chat = newChat()
        chat.librarySearch = LibraryStore.shared.isReady
        chat.webSearch = false
        engine.send(question, in: chat)
        Readiness.shared.watch(chat, engine: engine)
        #endif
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
        // Deleting the open chat stays in the list, and in its search.
        if excluding == nil {
            page = nil
            pagePath = []
            query = ""
            searchFocused = false
            compact = .detail
        }
        // Reuse an empty chat rather than stacking up empty ones: this device's own, since they sync,
        // and another device may be typing in one of its.
        if !emptyChat.isEmpty, let empty = conversations.first(where: {
            $0.stateID == emptyChat && $0.messages.isEmpty && $0 != excluding && !$0.isDeleted && $0.modelContext != nil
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
        emptyChat = c.stateID
        selection = c
        return c
    }

    /// What the menu bar can do in this window.
    private var sceneActions: SceneActions {
        SceneActions(
            newChat: { newChat() }, showSettings: { showSettings() }, find: { find() },
            toggleSidebar: { toggleSidebar() }, sidebarVisible: isWide ? columns != .detailOnly : compact == .sidebar,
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
        guard page == nil, let selection, engine.running != selection.persistentModelID else { return nil }
        return value(selection)
    }

    /// Changes the open chat's Think First, Search the Web or Search Your Library from the menu bar, as the model
    /// picker does: remembered for new chats, and the model gets ready for the new system turn.
    private func changeChat(_ change: (Conversation) -> Void) {
        guard page == nil, let selection, engine.running != selection.persistentModelID else { return }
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
            engine: engine,
            settings: { showSettings($0) },
            sheet: { sheet = $0 },
            sidebar: { if isWide { columns = .all } else { compact = .sidebar } },
            toggleSidebar: { toggleSidebar() },
            search: { query = $0 },
            find: { find() },
            page: { show($0, at: $1) },
            home: { openHome($0) },
            open: { title in if let c = conversations.first(where: { $0.title == title }) { show(c) } },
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

    /// The model button. Dimmed while its chat answers or a page is in the chat's place; it and its item are always enabled.
    let modelButton = UIButton(configuration: .plain())
    weak var modelMenu: UIViewController?
    private var look: ModelLook?
    var isDimmed = false {
        didSet {
            modelButton.alpha = isDimmed ? 0.45 : 1
            modelButton.isUserInteractionEnabled = !isDimmed
            if isDimmed { modelButton.accessibilityTraits.insert(.notEnabled) } else { modelButton.accessibilityTraits.remove(.notEnabled) }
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

/// "Delete “…”?", over the window, or on `row` only when it's the one being deleted.
private struct DeleteQuestion: ViewModifier {
    @Binding var deleting: Conversation?
    var row: Conversation?
    let delete: (Conversation) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Delete “\(deleting?.title ?? "")”?",
            isPresented: Binding(get: { deleting != nil && (row == nil || row == deleting) }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { c in
            Button("Delete Chat", role: .destructive) { withAnimation { delete(c) } }
        } message: { c in
            Text(c.pinned ? "What you kept from it goes too. This can't be undone." : "This can't be undone.")
        }
    }
}

/// Buttons in a scroll view's own bottom inset (the comparison's): on iOS 26 a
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

#if targetEnvironment(macCatalyst)
/// The Mac's search field, as the system drew it in the sidebar: a glass capsule under the title bar.
struct MacSearchField: View {
    let prompt: String
    @Binding var text: String
    let focused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").fontWeight(.medium).foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(prompt, text: $text, prompt: Text(prompt).fontWeight(.medium))
                .textFieldStyle(.plain)
                .focused(focused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .onKeyPress(.escape) {
                    text = ""
                    focused.wrappedValue = false
                    return .handled
                }
            if !text.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") { text = "" }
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
}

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

// SPDX-License-Identifier: GPL-3.0-or-later

import LlamaKit
import SwiftData
import SwiftUI

/// The sidebar's pages, in the chat's place while they're open.
enum SidebarPage: Hashable {
    case library, kept
    #if !targetEnvironment(macCatalyst)
    /// Get Ready, for the model and guides an iPhone or iPad keeps (`GetReadyView`).
    case ready
    #endif

    var title: String {
        switch self {
        #if !targetEnvironment(macCatalyst)
        case .ready: "Get Ready"
        #endif
        case .library: "Library"
        case .kept: "Kept"
        }
    }
}

/// What a page pushes.
enum LibraryStep: Hashable {
    case shelf(LibraryShelf)
    /// `from`: the page it was opened on, for the Mac's back button.
    case article(ArticleRequest, from: String)
    #if !targetEnvironment(macCatalyst)
    case offlineTest
    #endif

    var title: String {
        switch self {
        case .shelf(let shelf): shelf.title
        case .article(let article, _): article.title
        #if !targetEnvironment(macCatalyst)
        case .offlineTest: "Try It Offline"
        #endif
        }
    }
}

/// Library or Kept, with the shelves and articles they lead to.
struct SidebarPageView: View {
    let page: SidebarPage
    @Binding var path: [LibraryStep]
    /// Opens a kept answer in its chat.
    let openAnswer: (Conversation, UUID, Int?) -> Void
    /// Asks a new chat.
    let ask: (String) -> Void
    /// Asks a new chat, as Get Ready's test.
    let test: (String) -> Void
    /// iPad: New Chat, at the far right as in a chat. (The Mac's is in its title bar, iPhone's beside the chats.)
    let newChat: (() -> Void)?

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                switch page {
                case .library: ShelvesView(ask: ask) { path.append($0) }
                #if !targetEnvironment(macCatalyst)
                case .ready: GetReadyView { path.append($0) }
                #endif
                case .kept: KeptView(openAnswer: openAnswer) { path.append(.article($0, from: page.title)) }
                }
            }
            .modifier(PageTitle(title: page.title))
            .toolbar { NewChatItem(newChat: newChat) }
            .navigationDestination(for: LibraryStep.self) { step in
                switch step {
                #if !targetEnvironment(macCatalyst)
                case .offlineTest:
                    OfflineTestView(ask: test)
                        .modifier(PageTitle(title: step.title, back: page.title, pop: pop))
                        .toolbar { NewChatItem(newChat: newChat) }
                #endif
                case .shelf(let shelf):
                    ShelfView(shelf: shelf, ask: ask) { path.append(.article($0, from: shelf.title)) }
                        .modifier(PageTitle(title: shelf.title, back: page.title, pop: pop))
                        .toolbar { NewChatItem(newChat: newChat) }
                case .article(let article, let from):
                    PushedArticle(article: article, from: from, newChat: newChat, pop: pop)
                }
            }
        }
    }

    private func pop() { if !path.isEmpty { path.removeLast() } }
}

/// A shelf over the new chat, on iPhone.
struct ShelfSheet: View {
    let shelf: LibraryShelf
    let ask: (String) -> Void
    @State private var path: [ArticleRequest] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack(path: $path) {
            ShelfView(shelf: shelf, ask: { dismiss(); ask($0) }) { path.append($0) }
                .navigationTitle(shelf.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Close", systemImage: "xmark") { dismiss() } } }
                .navigationDestination(for: ArticleRequest.self) { article in
                    PushedArticle(article: article, from: shelf.title) { if !path.isEmpty { path.removeLast() } }
                }
        }
    }
}

private struct PushedArticle: View {
    let article: ArticleRequest
    let from: String
    var newChat: (() -> Void)?
    let pop: () -> Void

    var body: some View {
        ArticleReader(article: article, place: .pushed(from: from), newChat: newChat, close: pop)
            #if targetEnvironment(macCatalyst)
            .toolbar(.hidden, for: .navigationBar)
            #else
            .navigationTitle("Article")
            .toolbarTitleDisplayMode(.inline)
            #endif
    }
}

/// iPad: New Chat, last in a page's bar.
struct NewChatItem: ToolbarContent {
    let newChat: (() -> Void)?

    var body: some ToolbarContent {
        if let newChat {
            if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
            ToolbarItem(placement: .topBarTrailing) { Button("New Chat", systemImage: "square.and.pencil", action: newChat) }
        }
    }
}

/// A page's title: the system's bar on iPhone and iPad. The Mac's bars are hidden (`MacTitleBar`
/// draws the title), so a pushed page there has a row with its back button.
private struct PageTitle: ViewModifier {
    let title: String
    var back: String?
    var pop: () -> Void = {}

    func body(content: Content) -> some View {
        #if targetEnvironment(macCatalyst)
        VStack(spacing: 0) {
            if let back { PushedHeader(title: "", back: back, action: pop) {} }
            content
        }
        .toolbar(.hidden, for: .navigationBar)
        #else
        content.navigationTitle(title).toolbarTitleDisplayMode(back == nil ? .inlineLarge : .inline)
        #endif
    }
}

// MARK: - Library

/// Every shelf, and a search of them all.
private struct ShelvesView: View {
    let ask: (String) -> Void
    let open: (LibraryStep) -> Void
    @Environment(Engine.self) private var engine
    @Environment(\.showLibrary) private var showLibrary

    var body: some View {
        let shelves = LibraryShelf.all(engine)
        if shelves.isEmpty {
            ContentUnavailableView {
                Label("Nothing to Look Up Yet", systemImage: "books.vertical")
            } description: {
                Text(Device.isMac ? "Choose a folder of ZIM files, and look things up in them here with no internet."
                     : "Download a guide to first aid, medicines or storms, and look things up here with no internet.")
            } actions: {
                Button(Device.isMac ? "Set Up Library" : "Choose What to Download") { showLibrary() }
                    .buttonStyle(.borderedProminent).foregroundStyle(.black)
            }
        } else {
            ArticleSearch(shelf: nil, prompt: "Search the library", ask: ask, open: { open(.article($0, from: "Library")) }) {
                Section {
                    ForEach(shelves) { shelf in
                        Button { open(.shelf(shelf)) } label: {
                            HStack(spacing: 12) {
                                ShelfIcon(symbol: shelf.symbol)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(shelf.title).foregroundStyle(Color(.label))
                                    Text(shelf.source).font(.footnote).foregroundStyle(Color.quietLabel)
                                }
                                Spacer(minLength: 0)
                                Chevron()
                            }
                            .contentShape(.rect)
                        }
                    }
                }
                Section {
                    Button(Device.isMac ? "Library Settings…" : "Get or Remove Guides") { showLibrary() }.foregroundStyle(.tint)
                }
            }
        }
    }
}

/// One shelf: articles to start from, and a search of it.
private struct ShelfView: View {
    let shelf: LibraryShelf
    let ask: (String) -> Void
    let open: (ArticleRequest) -> Void
    @Environment(Engine.self) private var engine

    var body: some View {
        ArticleSearch(shelf: shelf, prompt: LibraryShelf.searchesShelves(engine) ? "Search \(shelf.title)" : "Search the library", ask: ask, open: open) {
            if shelf.topics.isEmpty {
                Section {} footer: { Text("Search to find an article.") }
            } else {
                Section {
                    ForEach(shelf.topics, id: \.self) { topic in
                        Button { open(shelf.article(topic)) } label: {
                            HStack {
                                Text(topic.title).foregroundStyle(Color(.label))
                                Spacer(minLength: 0)
                                Chevron()
                            }
                            .contentShape(.rect)
                        }
                    }
                } header: {
                    Text("Start Here")
                } footer: {
                    Text(shelf.id.hasPrefix("nhs.uk") ? "From the UK's National Health Service, in your library. Names, doses and phone numbers can differ in the US."
                         : "From \(shelf.source), in your library.")
                }
            }
        }
    }
}

/// A list with a search field: `browse` until something is typed, then a way to ask Lantern that
/// and the articles it finds.
private struct ArticleSearch<Browse: View>: View {
    let shelf: LibraryShelf?
    let prompt: String
    let ask: (String) -> Void
    let open: (ArticleRequest) -> Void
    @ViewBuilder let browse: () -> Browse
    @Environment(Engine.self) private var engine
    @State private var query = ""
    @State private var results: [LibraryLookup.Result] = []
    /// The words `results` are for.
    @State private var searched = ""
    /// Why it couldn't search: a Mac that can't be reached.
    @State private var problem: String?
    #if targetEnvironment(macCatalyst)
    @FocusState private var focused: Bool
    #endif

    private var words: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        #if targetEnvironment(macCatalyst)
        VStack(spacing: 0) {
            MacSearchField(prompt: prompt, text: $query, focused: $focused).padding(.horizontal, 12)
            list
        }
        .frame(maxWidth: ChatViewController.maxTextWidth)
        .frame(maxWidth: .infinity)
        #else
        list
        #endif
    }

    private var list: some View {
        List {
            if words.isEmpty {
                browse()
            } else {
                Section {
                    Button { ask(words) } label: {
                        Label { Text("Ask Lantern “\(words)”").lineLimit(2).foregroundStyle(Color(.label)) } icon: { Image(systemName: "flame.fill") }
                    }
                    .disabled(engine.isBusy)
                }
                Section {
                    ForEach(results, id: \.id) { result in
                        Button { open(ArticleRequest(id: result.id, title: result.title, source: result.source)) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(result.title).foregroundStyle(Color(.label))
                                Text(shelf == nil || !LibraryShelf.searchesShelves(engine) ? result.source : result.excerpt)
                                    .font(.footnote).foregroundStyle(Color.quietLabel).lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                        }
                    }
                } header: {
                    if !results.isEmpty { Text("Articles") }
                } footer: {
                    if results.isEmpty, searched == words { Text(problem ?? "No articles found.") }
                }
            }
        }
        #if targetEnvironment(macCatalyst)
        .buttonStyle(.plain)
        .scrollContentBackground(.hidden)
        #else
        // iPhone: where the system puts it, as in the sidebar. On iPad that's a corner of the bar.
        .searchable(text: $query, placement: UIDevice.current.userInterfaceIdiom == .phone ? .automatic : .navigationBarDrawer(displayMode: .always), prompt: prompt)
        #endif
        .task(id: words) {
            let words = words
            guard !words.isEmpty else { results = []; searched = ""; return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            let found = await LibraryShelf.search(words, on: shelf, engine: engine)
            guard !Task.isCancelled else { return }
            results = found.results ?? []
            problem = found.error
            searched = words
        }
    }
}

struct Chevron: View {
    var body: some View {
        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(Color(.tertiaryLabel)).accessibilityHidden(true)
    }
}

// MARK: - Kept

/// Everything kept, the latest first. Swipe or the menu lets one go.
private struct KeptView: View {
    let openAnswer: (Conversation, UUID, Int?) -> Void
    let openArticle: (ArticleRequest) -> Void
    @Query(filter: #Predicate<Conversation> { $0.pinned }) private var chats: [Conversation]
    @State private var articles = KeptArticles.shared

    var body: some View {
        let kept = KeptItem.all(in: chats, articles: articles.list)
        if kept.isEmpty {
            ContentUnavailableView("Nothing Kept Yet", systemImage: "bookmark",
                                   description: Text("Use the bookmark under an answer or on an article to find it here again."))
        } else {
            List {
                ForEach(kept) { item in
                    Button {
                        switch item.kind {
                        case .answer(let chat, let message, let version): openAnswer(chat, message, version)
                        case .article(let article): openArticle(article)
                        }
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: item.isArticle ? "book" : "bookmark.fill").foregroundStyle(.tint).frame(width: 22)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).foregroundStyle(Color(.label)).lineLimit(2)
                                Text("\(item.detail), \(item.date.formatted(.dateTime.month(.abbreviated).day()))")
                                    .font(.footnote).foregroundStyle(Color.quietLabel)
                            }
                            Spacer(minLength: 0)
                            Chevron()
                        }
                        .contentShape(.rect)
                    }
                    .accessibilityElement(children: .combine)
                    .swipeActions { Button("Remove", systemImage: "bookmark.slash") { withAnimation { item.remove() } }.tint(.red) }
                    .contextMenu { Button("Remove from Kept", systemImage: "bookmark.slash") { withAnimation { item.remove() } } }
                }
            }
            #if targetEnvironment(macCatalyst)
            .buttonStyle(.plain)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: ChatViewController.maxTextWidth)
            .frame(maxWidth: .infinity)
            #endif
        }
    }
}

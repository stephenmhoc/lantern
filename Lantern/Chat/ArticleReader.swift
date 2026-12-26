// SPDX-License-Identifier: GPL-3.0-or-later

import LlamaKit
import SwiftUI
import UIKit

/// An article to open from an answer: one the model read, or one its search found.
struct ArticleRequest: Identifiable, Hashable {
    /// `<archive id>/<entry path>`, as the library's API takes it.
    let id: String
    let title: String
    /// The archive's title: "MDWiki Medical Encyclopedia".
    let source: String
    /// The section the model asked for, where the article opens.
    var section: String?
    /// The text the model was shown, kept with the reply: what there is to read when the article
    /// isn't here any more, or its Mac is away.
    var excerpt: String?
    /// Whether `excerpt` is passages from around the article, which are marked in it.
    var isPassages = false
    /// The answer it was read for, whose sentences are marked in the article (`UsedSentences`).
    var answer: String?

    /// "Wikipedia, in your library".
    var place: String { source.isEmpty ? "In your library" : "\(source), in your library" }
}

extension ArticleRequest {
    init(read lookup: LibraryLookup) {
        self.init(id: lookup.id ?? "", title: lookup.title ?? lookup.id ?? "Article", source: lookup.sourceTitle ?? "",
                  section: lookup.section, excerpt: lookup.text)
    }

    /// What a search on a device brought back from one article.
    init(passages result: LibraryLookup.Result) {
        self.init(id: result.id, title: result.title, source: result.source, excerpt: result.excerpt, isPassages: true)
    }
}

/// A library article, whole, from this device's library or a Mac's: beside the chat on the Mac and
/// a wide iPad, a sheet on iPhone. With neither to hand, the part of it the reply kept.
struct ArticleReader: View {
    let article: ArticleRequest
    var place = Place.beside
    /// iPad, pushed: New Chat after the article's own buttons, at the far right.
    var newChat: (() -> Void)?
    let close: () -> Void
    @Environment(Engine.self) private var engine
    @State private var state = Loading.loading
    @State private var finder = ArticleText.Finder()
    @State private var attempt = 0
    @State private var kept = KeptArticles.shared

    /// Where it is, which its header follows.
    enum Place: Equatable {
        /// Beside the chat: its buttons are together at the left.
        case beside
        /// In a sheet of its own: the title sits between them.
        case sheet
        /// Pushed from the page named: the system's bar has the buttons (the Mac draws a row).
        case pushed(from: String)
    }

    private var inSheet: Bool { place == .sheet }

    private struct Load: Equatable {
        let article: ArticleRequest
        let attempt: Int
    }

    enum Loading: Equatable {
        case loading
        case shown(String)
        /// Only the reply's own copy, and why.
        case excerpt(String, why: String)
        case failed(String)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            switch state {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .shown(let text):
                ArticleText(article: article, text: text, note: nil, finder: finder)
            case .excerpt(let text, let why):
                ArticleText(article: article, text: text, note: why, finder: finder)
            case .failed(let why):
                ContentUnavailableView {
                    Label("Can't Open “\(article.title)”", systemImage: "book.closed")
                } description: {
                    Text(why)
                } actions: {
                    Button("Try Again") { attempt += 1 }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .background(Color(.systemBackground))
        .task(id: Load(article: article, attempt: attempt)) { await load() }
        .accessibilityAction(.escape, close)
    }

    @ViewBuilder private var header: some View {
        if case .pushed(let page) = place {
            #if targetEnvironment(macCatalyst)
            PushedHeader(title: "", back: page, action: close) {
                keepButton
                button("Find in Article", "magnifyingglass") { finder.find() }.disabled(!hasText)
            }
            #else
            Color.clear.frame(height: 0).toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Find in Article", systemImage: "magnifyingglass") { finder.find() }.disabled(!hasText)
                    Button(isKept ? "Remove from Kept" : "Keep", systemImage: isKept ? "bookmark.fill" : "bookmark") { kept.toggle(article) }
                        .disabled(!hasText && !isKept)
                        .tint(isKept ? Color(uiColor: GlowView.amber) : nil)
                }
                NewChatItem(newChat: newChat)
            }
            #endif
        } else {
            ZStack {
                if inSheet { Text("Article").font(.headline) }
                HStack(spacing: inSheet ? 8 : 4) {
                    if inSheet {
                        button("Find in Article", "magnifyingglass") { finder.find() }.disabled(!hasText)
                        keepButton
                        Spacer()
                        button("Close", "xmark", action: close)
                    } else {
                        button("Close Article", "xmark", action: close)
                        button("Find in Article", "magnifyingglass") { finder.find() }.disabled(!hasText)
                        keepButton
                        Spacer()
                    }
                }
            }
            .padding(.horizontal, inSheet ? 16 : 10)
            .frame(height: Device.isMac ? 44 : inSheet ? 68 : 52)
        }
    }

    private var isKept: Bool { kept.contains(article.id) }

    private var keepButton: some View {
        button(isKept ? "Remove from Kept" : "Keep", isKept ? "bookmark.fill" : "bookmark",
               color: isKept ? Color(uiColor: GlowView.amber) : Color(.label)) { kept.toggle(article) }
            .disabled(!hasText && !isKept)
    }

    private var hasText: Bool {
        switch state { case .shown, .excerpt: true; default: false }
    }

    private func button(_ title: String, _ symbol: String, color: Color = Color(.label), action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: Device.isMac ? 14 : 17, weight: Device.isMac ? .regular : .medium))
                .foregroundStyle(color)
                .frame(width: Device.isMac ? 30 : 44, height: Device.isMac ? 30 : 44)
                .background { if inSheet, !Device.isMac { Circle().fill(Color(.tertiarySystemFill)) } }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .help(title)
        .accessibilityLabel(title)
    }

    private func load() async {
        // What the reply kept is here already: read that while the Mac is asked for the rest, which
        // takes a while to fail when it's asleep or away.
        if let excerpt = article.excerpt, !excerpt.isEmpty {
            state = .excerpt(excerpt, why: "This is the part Lantern read for its answer. Getting the whole article…")
        } else {
            state = .loading
        }
        let result = await engine.article(article.id)
        guard !Task.isCancelled else { return }
        if let text = result.text, !text.isEmpty {
            state = .shown(whole(text, total: result.total))
        } else {
            let why = result.error ?? "The library didn't answer."
            if let excerpt = article.excerpt, !excerpt.isEmpty {
                state = .excerpt(excerpt, why: "\(why) This is the part Lantern read for its answer.")
            } else {
                state = .failed(why)
            }
        }
    }

    /// The text as read, and where a very long article was cut, saying so: with the part the answer
    /// was written from after it, if that was further on.
    private func whole(_ text: String, total: Int?) -> String {
        guard let total, total > text.count else { return text }
        var text = text + "\n\nThis article is too long to show whole. It goes on after this."
        if let section = article.section, let excerpt = article.excerpt, !excerpt.isEmpty,
           !text.localizedCaseInsensitiveContains("## \(section)") {
            text += "\n\n## \(section)\n" + excerpt
        }
        return text
    }
}

extension Engine {
    /// An article's whole text (up to what a library gives at once): from this device's library if
    /// it's there, else from the Mac whose library has it: the one that answers now if it does,
    /// else either Mac this device uses.
    func article(_ id: String) async -> LibraryLookup {
        #if DEBUG
        if DebugLibrary.fake != nil, let text = DebugLibrary.article(id) { return text }
        #endif
        #if !targetEnvironment(macCatalyst)
        if library.isReady, let read = await library.local.read(id, length: 100_000) { return read }
        #endif
        var links = [ModelSelection.shared.link, thisMac, mac].compactMap { $0 }.filter(\.isConfigured)
        links = links.enumerated().filter { i, link in !links[..<i].contains { $0 === link } }.map(\.element)
        let archive = id.split(separator: "/").first.map(String.init) ?? id
        // First the Mac known to have it; another may, with its library not listed yet.
        let known = links.filter { $0.library?.sources?.contains { $0.id == archive } == true }
        links = known + links.filter { link in !known.contains { $0 === link } }
        var answer = LibraryLookup.read(id)
        answer.error = Device.isMac ? "It's in another device's library." : "It isn't in this \(Device.name)'s library."
        for (i, link) in links.enumerated() where !Task.isCancelled {
            if link.route.host == nil { await link.resolve() }
            let read = await link.lookUp(.read(id), length: 50_000)
            if read.error == nil { return read }
            if i == 0 { answer = read }  // the likeliest Mac's reason
        }
        return answer
    }
}

/// The article's text: its title and source, then the text the library makes of it, whose headings
/// are lines starting "##" and list items lines starting "- ". One text view, so a selection can
/// run through it and Find is the system's.
private struct ArticleText: UIViewRepresentable {
    let article: ArticleRequest
    let text: String
    let note: String?
    let finder: Finder

    /// The way from the header's button to the text view's Find.
    final class Finder {
        weak var view: UITextView?
        func find() { view?.findInteraction?.presentFindNavigator(showingReplace: false) }
    }

    final class Coordinator {
        var shown: ArticleText?
        var size: DynamicTypeSize?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isFindInteractionEnabled = true
        view.alwaysBounceVertical = true
        view.backgroundColor = .clear
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 8, left: 24, bottom: 32, right: 24)
        view.textContainer.lineFragmentPadding = 0
        finder.view = view
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        finder.view = view
        if let shown = context.coordinator.shown, shown.article == article, shown.text == text, shown.note == note,
           context.coordinator.size == context.environment.dynamicTypeSize { return }
        context.coordinator.size = context.environment.dynamicTypeSize
        context.coordinator.shown = self
        let (rendered, target) = Self.render(article: article, text: text, note: note)
        view.attributedText = rendered
        view.contentOffset = CGPoint(x: 0, y: -view.adjustedContentInset.top)
        guard let target else { return }
        // To the section the model read, once the text has its width.
        DispatchQueue.main.async { [weak view] in
            guard let view, let start = view.position(from: view.beginningOfDocument, offset: target) else { return }
            view.layoutIfNeeded()
            let y = view.caretRect(for: start).minY - 12
            let last = max(-view.adjustedContentInset.top, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
            view.setContentOffset(CGPoint(x: 0, y: min(max(0, y), last)), animated: false)
        }
    }

    /// The styled text, and where the asked-for section starts in it.
    static func render(article: ArticleRequest, text: String, note: String?) -> (NSAttributedString, Int?) {
        let out = NSMutableAttributedString()
        var target: Int?
        func add(_ line: String, _ font: UIFont, _ color: UIColor = .label, before: CGFloat = 0, after: CGFloat = 10, indent: CGFloat = 0) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacingBefore = before
            paragraph.paragraphSpacing = after
            paragraph.lineSpacing = 3
            paragraph.headIndent = indent
            paragraph.tabStops = indent > 0 ? [NSTextTab(textAlignment: .left, location: indent)] : []
            out.append(NSAttributedString(string: line + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]))
        }
        func isTarget(_ name: String) -> Bool {
            guard target == nil, note == nil, let section = article.section, !section.isEmpty, !name.isEmpty else { return false }
            return name.localizedCaseInsensitiveContains(section) || section.localizedCaseInsensitiveContains(name)
        }
        let body = UIFont.preferredFont(forTextStyle: .body)
        // The sentences the answer used are marked, and it opens at the first of them; with none
        // to tell, at the first passage the model was given, unmarked. (A passage may be part of a
        // long paragraph, or cut short with an ellipsis.)
        let passages = article.isPassages && note == nil ? article.excerpt ?? "" : ""
        let marked = passages.isEmpty ? [] : UsedSentences.find(in: passages, answer: article.answer ?? "")
        let first = marked.isEmpty ? passages.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "…- ").union(.whitespaces)) }
            .first { !$0.hasPrefix("#") && $0.count > 24 } : nil
        var heading: Int?
        add(article.title, UIFont.preferredFont(forTextStyle: .title1).bold(), after: 4)
        add(article.place, .preferredFont(forTextStyle: .subheadline), .quietLabel, after: 12)
        if let note { add(note, .preferredFont(forTextStyle: .footnote), .quietLabel, after: 14) }
        for (i, line) in text.components(separatedBy: "\n").enumerated() {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || (i == 0 && line.drop { $0 == "#" || $0 == " " } == article.title) { continue }
            if line.hasPrefix("## ") {
                let name = String(line.dropFirst(3))
                if isTarget(name) { target = out.length }
                heading = out.length
                add(name, UIFont.preferredFont(forTextStyle: .title3).bold(), before: 14, after: 6)
            } else if line.hasPrefix("###") {
                let name = String(line.drop { $0 == "#" || $0 == " " })
                if isTarget(name) { target = out.length }
                heading = heading ?? out.length
                add(name, UIFont.preferredFont(forTextStyle: .headline), before: 8, after: 4)
            } else {
                let start = out.length
                if line.hasPrefix("- ") {
                    add("•\t" + line.dropFirst(2), body, after: 4, indent: 18)
                } else {
                    add(line, body)
                }
                if target == nil, let first, line.contains(first) { target = heading ?? start }
                for sentence in marked where line.contains(sentence) {
                    let shown = out.mutableString.substring(from: start) as NSString
                    let range = shown.range(of: sentence)
                    guard range.location != NSNotFound else { continue }
                    if target == nil { target = heading ?? start }
                    out.addAttribute(.backgroundColor, value: UIColor.passage, range: NSRange(location: start + range.location, length: range.length))
                }
                heading = nil
            }
        }
        return (out, target)
    }
}

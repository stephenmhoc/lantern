// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Observation
import SwiftData

/// What was kept to find again: an answer in a chat, or a library article. The new chat's page
/// lists the latest and the sidebar's Kept all of them.
struct KeptItem: Identifiable, Hashable {
    enum Kind: Hashable {
        /// `version`: which of `StoredMessage.allVersions`; nil when it's the one shown.
        case answer(Conversation, message: UUID, version: Int?)
        case article(ArticleRequest)
    }

    let kind: Kind
    let title: String
    /// Where it's from: the model, or the article's source.
    let detail: String
    let date: Date

    var id: Kind { kind }
    var isArticle: Bool { if case .article = kind { true } else { false } }

    /// Everything kept, the latest first. `chats`: those that may hold a kept answer (`pinned`).
    static func all(in chats: [Conversation], articles: [KeptArticles.Article]) -> [KeptItem] {
        var items = articles.map {
            KeptItem(kind: .article(ArticleRequest(id: $0.id, title: $0.title, source: $0.source)),
                     title: $0.title, detail: $0.source.isEmpty ? "Article" : $0.source, date: $0.date)
        }
        for chat in chats where chat.pinned && !chat.isDeleted && chat.modelContext != nil {
            let messages = chat.messages
            for (i, m) in messages.enumerated() where m.kept != nil || m.versions != nil {
                let (list, current) = m.allVersions
                for (v, answer) in list.enumerated() {
                    guard let date = answer.kept else { continue }
                    items.append(KeptItem(
                        kind: .answer(chat, message: m.id, version: v == current ? nil : v), title: title(of: i, in: messages, chat: chat),
                        detail: answer.metrics?.modelTitle ?? ChatSearch.modelName(answer.footnote) ?? "Answer", date: date))
                }
            }
        }
        return items.sorted { $0.date > $1.date }
    }

    /// The chat's title for the answer to its first question, the question itself for a later one.
    private static func title(of index: Int, in messages: [StoredMessage], chat: Conversation) -> String {
        guard let asked = messages[..<index].lastIndex(where: \.isUser),
              messages[..<asked].contains(where: \.isUser),
              let line = messages[asked].content.split(whereSeparator: \.isNewline).first else { return chat.title }
        return String(line)
    }

    func remove() {
        switch kind {
        case .answer(let chat, let message, let version): chat.keep(false, message: message, version: version)
        case .article(let article): if KeptArticles.shared.contains(article.id) { KeptArticles.shared.toggle(article) }
        }
    }
}

extension Conversation {
    /// Keeps an answer or lets it go: the one shown, or one of its other versions.
    @MainActor func keep(_ keep: Bool, message id: UUID, version: Int? = nil) {
        guard let i = index(of: id), !messages[i].isUser else { return }
        let date: Date? = keep ? .now : nil
        let current = messages[i].allVersions.current
        if let version, version != current {
            let v = version < current ? version : version - 1
            guard messages[i].versions?.indices.contains(v) == true else { return }
            messages[i].versions![v].kept = date
        } else {
            messages[i].kept = date
        }
        repairKept()
        try? modelContext?.save()
    }

    /// Makes `pinned` match the messages: iCloud merges the two apart, so after a change on
    /// another device they can disagree. Checked as the chat opens.
    @MainActor func repairKept() {
        let any = messages.contains { $0.kept != nil || $0.versions?.contains { $0.kept != nil } == true }
        if pinned != any { pinned = any }
    }
}

/// The articles kept on this device. Not synced: each device has a library of its own.
@Observable
final class KeptArticles {
    static let shared = KeptArticles()

    struct Article: Codable, Hashable {
        let id: String
        let title: String
        let source: String
        let date: Date
    }

    private(set) var list: [Article]
    private static let key = "kept.articles"

    private init() {
        let data = UserDefaults.standard.data(forKey: Self.key)
        list = data.flatMap { try? JSONDecoder().decode([Article].self, from: $0) } ?? []
    }

    func contains(_ id: String) -> Bool { list.contains { $0.id == id } }

    func toggle(_ article: ArticleRequest) {
        if contains(article.id) {
            list.removeAll { $0.id == article.id }
        } else {
            list.insert(Article(id: article.id, title: article.title, source: article.source, date: .now), at: 0)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: Self.key)
    }
}

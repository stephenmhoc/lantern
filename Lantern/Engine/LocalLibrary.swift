// SPDX-License-Identifier: GPL-3.0-or-later

#if !targetEnvironment(macCatalyst)
import Foundation
import LlamaKit
import os
import ZimCore

/// The library on this iPhone or iPad: a folder of ZIM archives, searched and read here by ZimKit.
/// Its calls block, so they run on a queue of their own; opened by the first that needs it.
nonisolated final class LocalLibrary: Sendable {
    /// An open library, freed once nothing uses it.
    private final class Open: @unchecked Sendable {
        let library: OpaquePointer
        let sources: [LibraryInfo.Source]

        init?(folder: URL) {
            guard let library = zk_library_new() else { return nil }
            self.library = library
            // Settled: files are moved in whole.
            let answer = LocalLibrary.decode(Sources.self, zk_open(library, folder.path, 0))
            sources = (answer?.sources ?? []).map {
                .init(id: $0.id, title: $0.title, pages: $0.pages, bytes: $0.bytes, date: $0.date,
                      search: $0.search ?? "full", searched: $0.searched ?? true, duplicate: $0.duplicate ?? false)
            }
        }

        deinit { zk_library_free(library) }
    }

    private struct Sources: Decodable { let sources: [BridgeAPI.Catalog.Library.Source] }

    private let folder: URL
    private let queue = DispatchQueue(label: "library", qos: .userInitiated, attributes: .concurrent)
    private let open = OSAllocatedUnfairLock<Open?>(initialState: nil)
    /// Held while opening, so two callers don't both.
    private let opening = NSLock()

    init(folder: URL) { self.folder = folder }

    /// Lets go of the archives and their caches: after the folder changed, or when memory is short.
    /// Calls already running finish first; later ones open the folder as it is then.
    func close() { queue.async(flags: .barrier) { self.open.withLock { $0 = nil } } }

    /// What it holds, in the order it's searched.
    func sources() async -> [LibraryInfo.Source] { await run { $0.sources } ?? [] }

    /// Fills in a model's search with the passages that answer `question`.
    func passages(_ asked: LibraryLookup, question: String, length: Int) async -> LibraryLookup {
        var lookup = asked
        lookup.passages = true
        let answer = await run { Self.decode(BridgeAPI.LibrarySearchAnswer.self, zk_passages($0.library, asked.query ?? "", question, Int32(length))) }
        guard let answer = answer ?? nil else {
            lookup.error = "The library couldn't be read."
            return lookup
        }
        lookup.results = answer.results.map { .init(id: $0.id, title: $0.title, source: $0.source ?? "", excerpt: $0.excerpt ?? "") }
        return lookup
    }

    /// The best articles for words someone typed, in one archive or (`source` nil) all of them.
    func search(_ query: String, source: String? = nil, limit: Int) async -> [LibraryLookup.Result] {
        struct Search: Encodable { let query: String, source: String?, limit: Int, excerpt = 120 }
        guard let asked = try? JSONEncoder().encode(Search(query: query, source: source, limit: limit)) else { return [] }
        let answer = await run { Self.decode(BridgeAPI.LibrarySearchAnswer.self, zk_call($0.library, "search", String(decoding: asked, as: UTF8.self))) }
        return (answer ?? nil)?.results.filter { !$0.title.contains("(disambiguation)") }
            .map { .init(id: $0.id, title: $0.title, source: $0.source ?? "", excerpt: $0.excerpt ?? "") } ?? []
    }

    /// An article's text, or nil if it isn't here.
    func read(_ id: String, length: Int) async -> LibraryLookup? {
        let answer = await run { Self.decode(BridgeAPI.LibraryReadAnswer.self, zk_read($0.library, id, nil, Int32(length))) }
        guard let answer = answer ?? nil, let text = answer.text else { return nil }
        var lookup = LibraryLookup.read(id)
        lookup.title = answer.title
        lookup.sourceTitle = answer.source
        lookup.text = text
        lookup.sections = answer.sections
        lookup.total = answer.total
        return lookup
    }

    private func run<T: Sendable>(_ body: @escaping @Sendable (Open) -> T) async -> T? {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: self.opened().map(body)) }
        }
    }

    private func opened() -> Open? {
        opening.withLock {
            if let current = open.withLock({ $0 }) { return current }
            let new = Open(folder: folder)
            open.withLock { $0 = new }
            return new
        }
    }

    /// A call's JSON as `T`; nil for its error object, which has none of `T`'s fields.
    private static func decode<T: Decodable>(_ type: T.Type, _ json: UnsafeMutablePointer<CChar>?) -> T? {
        guard let json else { return nil }
        defer { zk_string_free(json) }
        return try? JSONDecoder().decode(type, from: Data(bytes: json, count: strlen(json)))
    }
}
#endif

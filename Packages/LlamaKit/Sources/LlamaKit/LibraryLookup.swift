// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// One look in the user's library (the ZIM archives on this device, or that a Mac's bridge serves)
/// that a model made while answering: a `search_library` or a `read_article` call, as the model wrote it, and what came
/// back, or why it failed. Stored with the reply and sent back with the history, so what the model
/// is shown (`modelText`; on a device `deviceText`) comes from these fields alone and reads the same
/// every time.
public struct LibraryLookup: Sendable, Hashable, Codable {
    /// One article a search found.
    public struct Result: Sendable, Hashable, Codable {
        /// `<archive id>/<entry path>`, as `read_article` takes it.
        public var id: String
        public var title: String
        /// The archive's title: "WikiMed Medical Encyclopedia".
        public var source: String
        public var excerpt: String
        public init(id: String, title: String, source: String, excerpt: String) {
            self.id = id
            self.title = title
            self.source = source
            self.excerpt = excerpt
        }
    }

    /// `searchToolName` or `readToolName`, as called.
    public var tool: String
    /// A search's query, exactly as the model wrote it.
    public var query: String?
    /// A read's article id, exactly as the model wrote it.
    public var id: String?
    /// A read's section, exactly as the model wrote it; nil when it asked for none.
    public var section: String?
    /// A search's results, in the bridge's order.
    public var results: [Result]
    /// A read: the article's title, as found.
    public var title: String?
    /// A read: the archive it's from.
    public var sourceTitle: String?
    /// A read: the text the model was shown (the opening, or the section).
    public var text: String?
    /// A read: the article's section names, to ask for one.
    public var sections: [String]?
    /// A read: the article's (or section's) whole length in characters, when `text` is cut.
    public var total: Int?
    /// Why there's nothing: the library isn't ready, the article isn't there… Nil when it worked.
    public var error: String?
    /// The round of calls it was made in (1 for the reply's first), so the history sends it back
    /// in the turn it was streamed in. Nil for lookups from before rounds were kept: one turn.
    public var round: Int?
    /// A search whose results are the passages the model read, not excerpts to choose from: what a
    /// search on this device brings back. Nil otherwise.
    public var passages: Bool?

    public init(
        tool: String, query: String? = nil, id: String? = nil, section: String? = nil, results: [Result] = [],
        title: String? = nil, sourceTitle: String? = nil, text: String? = nil, sections: [String]? = nil,
        total: Int? = nil, error: String? = nil, round: Int? = nil
    ) {
        self.tool = tool
        self.query = query
        self.id = id
        self.section = section
        self.results = results
        self.title = title
        self.sourceTitle = sourceTitle
        self.text = text
        self.sections = sections
        self.total = total
        self.error = error
        self.round = round
    }

    /// A search, before it has run.
    public static func search(_ query: String) -> LibraryLookup { LibraryLookup(tool: searchToolName, query: query) }
    /// A read, before it has run.
    public static func read(_ id: String, section: String? = nil) -> LibraryLookup {
        LibraryLookup(tool: readToolName, id: id, section: section)
    }

    /// What a reply's status says while it runs: "Searching your library for “frostbite”",
    /// "Reading “Frostbite”" (the title guessed from the id's path), "Reading “Treatment” in “Frostbite”".
    public var activity: String {
        if isSearch { return "Searching your library for “\(query ?? "")”" }
        let id = id ?? ""
        let path = id.split(separator: "/", maxSplits: 1).last.map(String.init) ?? id
        let last = path.split(separator: "/").last.map(String.init) ?? path
        let name = (last.removingPercentEncoding ?? last).replacingOccurrences(of: "_", with: " ")
        if let section { return "Reading “\(section)” in “\(name)”" }
        return "Reading “\(name)”"
    }

    public var isSearch: Bool { tool == Self.searchToolName }
    public var isRead: Bool { tool == Self.readToolName }

    // MARK: The tools, as the model is offered them

    public static let searchToolName = "search_library"
    public static let readToolName = "read_article"

    /// `search_library`'s description, naming the sources searched (their titles, in search
    /// order): "Use it first…" is what made Inkling look things up rather than answer from memory.
    public static func searchDescription(sources: [String]) -> String {
        let shown = sources.prefix(12).joined(separator: ", ")
        let more = sources.count > 12 ? ", and \(sources.count - 12) more" : ""
        return """
            Search the user's own offline library, kept on their computer: \(shown)\(more). \
            Use it first for any factual, medical, safety, how-to, technical or reference question, \
            even when you think you know the answer, so the answer rests on these sources and can \
            name them. Returns the best-matching articles, each with an id and an excerpt.
            """
    }
    /// `search_library`'s description for a model on this device: fixed, so adding an archive
    /// doesn't change every chat's prompt (and make each one be read again).
    public static let deviceDescription = """
        Search the user's offline library on this device: encyclopedias and guides on medicine, \
        first aid, health, science, history, places, nature, technology and how to do things. \
        Always use it before answering a question of fact, medicine, safety or how-to, even when \
        you think you know the answer, and first of all when someone is hurt or ill: it takes a \
        moment. Returns passages from the best-matching articles. Not for greetings, arithmetic, \
        creative writing, or text the user gave you.
        """
    public static let queryDescription = "A few keywords, the main subject first, e.g. frostbite treatment."
    /// `query`'s for a model on this device. It names articles rather than writing keywords: an
    /// encyclopedia files "make water safe to drink" under Water purification, and that's a step a
    /// language model is good at and a search index isn't.
    public static let titlesDescription = "The titles of two or three encyclopedia articles likely to have the answer, best first, separated by commas, e.g. Frostbite, Hypothermia, Cold injury."
    public static let readDescription = """
        Read an article from the library by the id search_library gave. Returns its opening and the \
        names of its sections; ask for a section to read that part.
        """
    public static let idDescription = "The article's id, exactly as given."
    public static let sectionDescription = "A section's name, e.g. Treatment."

    /// What a device asks for: results per search, characters of each excerpt, characters of a read.
    public static let resultLimit = 5
    public static let excerptLimit = 500
    public static let readLength = 8000
    /// On a device, whose model has an 8K context: the characters of the passages one search brings
    /// back, together.
    public static let passageLength = 3600
    /// The same for a Mac's model, which has the room, and `read_article` for the rest.
    public static let macPassageLength = 8000
    /// Lookups one reply may make: calls past it aren't run, and the model is then asked to answer.
    public static let lookupLimit = 5

    // MARK: What the model reads

    /// The tool's result as the model reads it: the numbered articles with their ids, or the
    /// article's text and sections, or the failure, worded so it still answers.
    public var modelText: String {
        if let error {
            if isRead {
                var lines = ["The article couldn't be read: \(Self.sentence(error))"]
                if let sections, !sections.isEmpty { lines.append("Sections: \(sections.joined(separator: ", "))") }
                return lines.joined(separator: "\n")
            }
            return "The library couldn't be searched: \(Self.sentence(error)) Answer from what you already know, and say that you couldn't look it up."
        }
        if isRead {
            var lines: [String] = []
            let name = title ?? id ?? ""
            lines.append(sourceTitle.map { "\(name) — \($0)" } ?? name)
            if let section { lines.append("Section: \(section)") }
            let body = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { lines.append(body) }
            let shown = body.unicodeScalars.count
            if let total, total > shown {
                lines.append("(Cut at \(Self.grouped(shown)) of \(Self.grouped(total)) characters.)")
            }
            if let sections, !sections.isEmpty { lines.append("Sections: \(sections.joined(separator: ", "))") }
            return lines.joined(separator: "\n")
        }
        if results.isEmpty { return "Nothing in the library matched. Try other keywords, or answer from what you already know." }
        return results.enumerated().map { i, r in
            "[\(i + 1)] \(r.title) — \(r.source)\nid: \(r.id)\n\(r.excerpt)"
        }.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            + (passages == true
                ? "\n\nThese are the parts closest to the question. Answer from them, or read an article for more. Say which source you used."
                : "\n\nSay which source you used.")
    }

    /// A search's result as a model on this device reads it: the passages, without the ids only
    /// `read_article` needs, and how to use them.
    public var deviceText: String {
        if let error { return "The library couldn't be searched: \(Self.sentence(error)) Answer from what you know, and say that you couldn't look it up." }
        if results.isEmpty {
            return "Nothing in the library matched. Search again with other words, or say the library has nothing on it and answer from what you know."
        }
        return results.map { "\($0.title) (\($0.source)):\n\($0.excerpt)" }.joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            + "\n\nThese are from reference works the user keeps. Tell them plainly what these say to do or know, the most urgent first, with doses and other numbers only as they're written here. If something they asked isn't covered, say which part. If none of this is about what they asked, say the library has nothing on it and answer from what you know. End with the source's name."
    }

    /// What the passages are picked for: the question, after the one before it, since a follow-up
    /// ("What about for children?") says little alone.
    public static func question(in chat: [ChatMessage]) -> String {
        chat.filter { $0.role == .user }.suffix(2).map { turn in
            // As it was typed: not the day's note or the files that come before it
            // (`StoredMessage.chatMessage`), and on one line.
            let typed = turn.content.replacing(/^\(Today is [^\n]*\)\n\n/, with: "").replacing(/(?s)<file name=.*<\/file>/, with: "")
            return String(typed.split(whereSeparator: \.isWhitespace).joined(separator: " ").suffix(400))
        }.reversed().joined(separator: "\n")
    }

    /// What's left of a search in a chat that is read again: which articles it found. The answer
    /// it led to is right after it, and an 8K context fills quickly with passages.
    public var briefText: String {
        results.isEmpty ? deviceText : "Found: " + results.map { "\($0.title) (\($0.source))" }.joined(separator: "; ") + "."
    }

    /// The call's arguments as the model wrote them, keys sorted, absent ones left out: how the
    /// call renders back.
    public var arguments: [String: String] {
        var a: [String: String] = [:]
        if isSearch {
            a["query"] = query ?? ""
        } else {
            a["id"] = id ?? ""
            a["section"] = section
        }
        return a
    }

    /// "12,345", the same on every device (never the locale's separator: it's part of a prompt).
    static func grouped(_ n: Int) -> String {
        var digits = String(abs(n))
        var out = ""
        while digits.count > 3 {
            out = "," + digits.suffix(3) + out
            digits.removeLast(3)
        }
        return (n < 0 ? "-" : "") + digits + out
    }

    /// The error as a sentence ending in a full stop.
    static func sentence(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = t.last else { return "unknown error." }
        return ".!?".contains(last) ? t : t + "."
    }
}

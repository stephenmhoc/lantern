// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import LlamaKit

/// What Lantern says to the bridge on a Mac (`Bridge/`, `lantern-bridge`; see its README): the
/// OpenAI API (`/v1/models`, streamed `/v1/chat/completions`) passed to Splash, which serves one
/// model at a time, plus the bridge's own `/lantern/v1/…` (pairing, its info, the catalog).
nonisolated enum BridgeAPI {
    // MARK: Models

    struct ModelList: Decodable { let data: [Model] }

    struct Model: Decodable, Sendable {
        struct Info: Decodable, Sendable {
            let backend_name: String?
            let vision: Bool?
            let tools: Bool?
            let thinking: Bool?
            let context_length: Int?
        }
        let id: String
        let lantern: Info?

        /// "vision", "tools", "thinking", as the bridge lists them.
        var capabilities: Set<String> {
            var set: Set<String> = []
            if lantern?.vision == true { set.insert("vision") }
            if lantern?.tools == true { set.insert("tools") }
            if lantern?.thinking == true { set.insert("thinking") }
            return set
        }
    }

    struct Info: Decodable, Sendable {
        struct Splash: Decodable, Sendable { let state: String?; let message: String?; let version: String? }
        let name: String
        let version: String
        let splash: Splash?
    }

    /// Both ways of pairing answer with this (`proof` only for a typed code).
    struct Paired: Decodable {
        struct Tailnet: Decodable {
            /// "ok" or "not_configured" ("failed" from older bridges).
            let status: String
            let message: String?
            let address: String?
        }
        let token: String
        let name: String?
        let proof: String?
        let addresses: [String]?
        let tailnet: Tailnet?
    }

    /// The bridge's catalog (`GET /lantern/v1/models`, and `catalog` in the admin `/status`): the
    /// models it can serve, which one it serves, and Splash's state. Decoded with `decoder`
    /// (snake case to camel case), as the admin socket's answers are.
    struct Catalog: Decodable, Sendable, Equatable {
        struct Splash: Decodable, Sendable, Equatable {
            /// missing, outdated, installing, idle, starting, ready or failed.
            var state: String
            var message: String?
            var version: String?
            var homebrew: Bool?
            /// How the last Install or Update Splash failed, until one works (bridge 0.3.0 on).
            var installError: String?
        }

        struct Model: Decodable, Sendable, Equatable, Identifiable {
            var id: String
            var name: String
            /// Beside the name, for a smaller variant of the model (bridge 0.3.3 on): "compact".
            var variant: String?
            /// serving, loading, installed, not_installed, downloading, unsupported or failed.
            var state: String
            var installed: Bool?
            var current: Bool?
            var message: String?
            /// What a loading or paused model waits for (bridge 0.3.2 on): unloading, loading,
            /// preparing or paused; `message` says it ("Unloading Inkling 2 Mini…").
            var phase: String?
            var progress: Double?
            var bytesDone: Int64?
            var bytesTotal: Int64?
            var downloadBytes: Int64?
            /// The memory a Mac needs to run it, when it needs more than most.
            var minMemoryGb: Int?
            /// A download of it installs or updates Splash first, asked with `update_splash` (bridge
            /// 0.3.1 on): Splash is missing or too old for it, and Homebrew is there.
            var updateSplash: Bool?
            var vision: Bool?
            var tools: Bool?
            var thinking: Bool?
            var contextLength: Int?

            var capabilities: Set<String> {
                var set: Set<String> = []
                if vision == true { set.insert("vision") }
                if tools == true { set.insert("tools") }
                if thinking == true { set.insert("thinking") }
                return set
            }
        }

        /// The Mac's library: the ZIM archives in the folder picked in its Settings › Library, which
        /// its models search through `search_library` and `read_article` (bridge 0.4.0 on; nil from
        /// an older bridge, and the app then shows no library).
        struct Library: Decodable, Sendable, Equatable {
            /// none, starting, ready, empty, folder_missing, no_access or failed.
            var state: String
            /// What the state means now, in a line: why it failed, which files are still copying.
            var message: String?
            /// The folder's name ("Offline"); never a path for a device.
            var folder: String?
            /// The admin status only: the folder's path.
            var path: String?
            /// ZIM files in the folder not opened yet because they're still being copied.
            var waiting: Int?
            /// In search order (specialist first).
            var sources: [Source]?

            struct Source: Decodable, Sendable, Equatable, Identifiable {
                /// The archive's `Name` ("wikipedia_en_all"): the start of its articles' ids.
                var id: String
                var title: String
                var description: String?
                var language: String?
                var pages: Int?
                var bytes: Int64?
                /// "2026-08-01".
                var date: String?
                /// "full" (full text), "titles" (titles only) or "none" (unreadable).
                var search: String?
                /// False for an older copy of another source (`duplicate`) or one that can't be read.
                var searched: Bool?
                var duplicate: Bool?
                /// The admin status only: the file's name.
                var file: String?
            }

            /// Whether its models can look things up now.
            var isReady: Bool { state == "ready" }
            /// The sources searched, in search order.
            var searchedSources: [Source] { (sources ?? []).filter { $0.searched ?? true } }
        }

        var name: String?
        var bridge: String?
        var canSwitch: Bool?
        var current: String?
        var tailnetAddress: String?
        var splash: Splash?
        var models: [Model]
        var library: Library?

        var currentModel: Model? {
            guard let current, !current.isEmpty else { return nil }
            return models.first { $0.id == current }
        }
    }

    /// For the catalog and the admin socket: snake case keys, ISO 8601 dates.
    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    /// An error as the OpenAI API (and the bridge) word them.
    struct ErrorBody: Decodable {
        struct Detail: Decodable {
            let message: String?
            /// The bridge's: `model_changed`, `not_installed`, `unsupported`, `cannot_switch`…
            var code: String?
            /// With `model_changed`: the model it serves now.
            var model: String?
        }
        let detail: Detail?
        let text: String?
        enum CodingKeys: String, CodingKey { case error }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            detail = try? c.decode(Detail.self, forKey: .error)
            text = try? c.decode(String.self, forKey: .error)
        }
        var message: String? { detail?.message ?? text }
        var code: String? { detail?.code }
    }

    // MARK: A chat completion

    struct Request: Encodable {
        let model: String
        let messages: [Message]
        var stream = true
        var stream_options = ["include_usage": true]
        /// "high" or "none" (which the bridge makes Splash's "minimal"); left out for a model that doesn't think.
        var reasoning_effort: String?
        var tools: [Tool]?
        /// "none" for the last round of a reply that looked things up: the tools stay declared, so
        /// the prompt is the one the chat is sent with next, but the model answers.
        var tool_choice: String?
        var max_tokens: Int?
    }

    struct Message: Encodable {
        let role: String
        var content: Content?
        var tool_calls: [Call]?
        var tool_call_id: String?
    }

    /// Text, or text and images as parts (`image_url` with a data URL).
    enum Content: Encodable {
        case text(String)
        case parts([Part])

        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .text(let s): try c.encode(s)
            case .parts(let p): try c.encode(p)
            }
        }
    }

    struct Part: Encodable {
        struct ImageURL: Encodable { let url: String }
        let type: String
        var text: String?
        var image_url: ImageURL?
    }

    struct Call: Encodable {
        struct Function: Encodable { let name: String; let arguments: String }
        let id: String
        var type = "function"
        let function: Function
    }

    struct Tool: Encodable {
        struct Function: Encodable {
            struct Parameters: Encodable {
                struct Property: Encodable { let type: String; var `enum`: [String]? = nil; let description: String }
                var type = "object"
                let properties: [String: Property]
                let required: [String]
            }
            let name: String
            let description: String
            let parameters: Parameters
        }
        var type = "function"
        let function: Function

        static let webSearch = Tool(function: .init(
            name: WebSearch.toolName, description: WebSearch.toolDescription,
            parameters: .init(
                properties: [
                    "query": .init(type: "string", description: WebSearch.queryDescription),
                    "topic": .init(type: "string", enum: WebSearch.topics, description: WebSearch.topicDescription),
                ],
                required: ["query"])))

        /// `search_library`, naming the sources it searches (titles, in search order).
        static func searchLibrary(sources: [String]) -> Tool {
            Tool(function: .init(
                name: LibraryLookup.searchToolName, description: LibraryLookup.searchDescription(sources: sources),
                parameters: .init(
                    properties: ["query": .init(type: "string", description: LibraryLookup.queryDescription)],
                    required: ["query"])))
        }

        static let readArticle = Tool(function: .init(
            name: LibraryLookup.readToolName, description: LibraryLookup.readDescription,
            parameters: .init(
                properties: [
                    "id": .init(type: "string", description: LibraryLookup.idDescription),
                    "section": .init(type: "string", description: LibraryLookup.sectionDescription),
                ],
                required: ["id"])))
    }

    #if DEBUG
    /// `-dumpTools ["Source A|Source B|…"]` (Debug): prints every tool a Mac's model can be offered,
    /// exactly as requests send them, as one `TOOLS <json>` line, and quits. `scripts/library-eval.py`
    /// asks the models with these, so the eval can't drift from the app. The sources are the
    /// library's titles in search order (the planner's library when none are given).
    static func dumpToolsIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        guard let at = args.firstIndex(of: "-dumpTools") else { return }
        let given = args.indices.contains(at + 1) && !args[at + 1].hasPrefix("-") ? args[at + 1] : nil
        let sources = given.map { $0.split(separator: "|").map(String.init) } ?? [
            "Military Medicine", "Medical Library", "Canadian Prepper", "Canadian Prepper Bugout", "Urban Prepper",
            "WikiVet", "MDN Web Docs", "MDWiki Medical Encyclopedia", "WikiMed Medical Encyclopedia",
            "Project Gutenberg Library", "Wikipedia", "Stack Overflow",
        ]
        let tools = [Tool.webSearch, .searchLibrary(sources: sources), .readArticle]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(tools) else { exit(1) }
        print("TOOLS " + String(decoding: data, as: UTF8.self))
        fflush(stdout)
        exit(0)
    }
    #endif

    // MARK: The library (bridge 0.4.0 on)

    struct LibrarySearchRequest: Encodable {
        let query: String
        var limit = LibraryLookup.resultLimit
        var excerpt = LibraryLookup.excerptLimit
        /// With these the excerpts are the passages that answer the question, `length` characters
        /// together. A bridge from before them gives plain results.
        var question: String?
        var length: Int?
    }

    struct LibrarySearchAnswer: Decodable, Sendable {
        struct Result: Decodable, Sendable { let id: String; let title: String; let source: String?; let excerpt: String? }
        let results: [Result]
        let passages: Bool?
    }

    struct LibraryReadRequest: Encodable {
        let id: String
        var section: String?
        var length = LibraryLookup.readLength
    }

    struct LibraryReadAnswer: Decodable, Sendable {
        let id: String?
        let title: String?
        let source: String?
        let text: String?
        let sections: [String]?
        let total: Int?
    }

    // MARK: Its stream

    /// One `data:` line of the stream.
    struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                struct CallDelta: Decodable {
                    struct Function: Decodable { let name: String?; let arguments: String? }
                    let index: Int?
                    let id: String?
                    let function: Function?
                }
                let content: String?
                /// Splash's thinking (`reasoning` is the same under another server's name).
                let reasoning_content: String?
                let reasoning: String?
                let tool_calls: [CallDelta]?
            }
            let delta: Delta?
            let finish_reason: String?
        }
        struct Usage: Decodable { let prompt_tokens: Int?; let completion_tokens: Int? }
        let choices: [Choice]?
        let usage: Usage?
        let error: ErrorBody.Detail?
    }

    /// A tool call as it arrives in pieces: its id and name first, its arguments a bit at a time.
    struct PendingCall {
        var id = ""
        var name = ""
        var arguments = ""

        /// The library lookup it asks for, or nil if it isn't a usable `search_library` or
        /// `read_article` call. Arguments are kept as written (trimmed), absent ones nil.
        var lookup: LibraryLookup? {
            guard name == LibraryLookup.searchToolName || name == LibraryLookup.readToolName,
                  let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]
            else { return nil }
            func text(_ key: String) -> String? {
                let t = (object[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return t?.isEmpty == false ? t : nil
            }
            if name == LibraryLookup.searchToolName { return text("query").map { LibraryLookup.search($0) } }
            return text("id").map { LibraryLookup.read($0, section: text("section")) }
        }

        /// The search it asks for, or nil if it isn't a usable `web_search` call.
        var search: WebSearch? {
            guard name == WebSearch.toolName,
                  let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any],
                  let query = (object["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty
            else { return nil }
            let topic = (object["topic"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return WebSearch(query: query, topic: topic?.isEmpty == false ? topic : nil)
        }
    }

    // MARK: History

    /// The chat as the API's messages, exactly as `MacLink.stream` sent them live: a reply that
    /// searched or looked things up has a turn for each round of calls (its web searches, then its
    /// library lookups, each in order) with their results, then its answer. Calls are numbered
    /// through the chat (`call_1`, `call_2`…), as the live loop numbers them. Rendered from the
    /// stored fields alone, so it's the same each time. (Lookups and searches from before rounds
    /// were kept are one round.)
    static func messages(_ history: [ChatMessage]) -> [Message] {
        var calls = 0
        return history.flatMap { m -> [Message] in
            let searches = m.searches ?? [], lookups = m.lookups ?? []
            guard m.role == .assistant, !searches.isEmpty || !lookups.isEmpty else { return [message(m)] }
            let rounds = Set(searches.map { $0.round ?? 0 } + lookups.map { $0.round ?? 0 }).sorted()
            return rounds.flatMap { round in
                let searches = searches.filter { ($0.round ?? 0) == round }
                let lookups = lookups.filter { ($0.round ?? 0) == round }
                let ids = callIDs(after: calls, count: searches.count + lookups.count)
                calls += ids.count
                return toolMessages(
                    searches: searches, searchIDs: Array(ids.prefix(searches.count)),
                    lookups: lookups, lookupIDs: Array(ids.dropFirst(searches.count)))
            } + [Message(role: "assistant", content: .text(m.content))]
        }
    }

    /// The calls `messages` numbers in a history: where a new reply's calls carry on from.
    static func callCount(_ history: [ChatMessage]) -> Int {
        history.reduce(0) { $0 + ($1.role == .assistant ? ($1.searches?.count ?? 0) + ($1.lookups?.count ?? 0) : 0) }
    }

    /// `count` call ids after the first `after`: call_<after + 1>….
    static func callIDs(after: Int, count: Int) -> [String] {
        (0..<count).map { "call_\(after + $0 + 1)" }
    }

    static func message(_ m: ChatMessage) -> Message {
        let images = m.images ?? []
        guard !images.isEmpty else { return Message(role: m.role.rawValue, content: .text(m.content)) }
        let parts = [Part(type: "text", text: m.content)]
            + images.map { Part(type: "image_url", image_url: .init(url: "data:image/jpeg;base64,\($0.base64EncodedString())")) }
        return Message(role: m.role.rawValue, content: .parts(parts))
    }

    /// The model's turn that called (its web searches, then its library lookups), then each
    /// result in the same order. Anything the model wrote before calling isn't sent here: it's
    /// part of the reply's text, which goes back as its answer.
    static func toolMessages(
        searches: [WebSearch], searchIDs: [String], lookups: [LibraryLookup], lookupIDs: [String]
    ) -> [Message] {
        guard !searches.isEmpty || !lookups.isEmpty else { return [] }
        let calls = zip(searches, searchIDs).map { search, id in
            var arguments = ["query": search.query]
            arguments["topic"] = search.topic
            return Call(id: id, function: .init(name: WebSearch.toolName, arguments: json(arguments)))
        } + zip(lookups, lookupIDs).map { lookup, id in
            Call(id: id, function: .init(name: lookup.tool, arguments: json(lookup.arguments)))
        }
        return [Message(role: "assistant", content: nil, tool_calls: calls)]
            + zip(searches, searchIDs).map { Message(role: "tool", content: .text($0.modelText), tool_call_id: $1) }
            + zip(lookups, lookupIDs).map { Message(role: "tool", content: .text($0.modelText), tool_call_id: $1) }
    }

    /// A call's arguments as JSON, keys sorted, so a call renders the same each time.
    private static func json(_ arguments: [String: String]) -> String {
        (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

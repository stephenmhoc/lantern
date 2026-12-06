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

        var name: String?
        var bridge: String?
        var canSwitch: Bool?
        var current: String?
        var tailnetAddress: String?
        var splash: Splash?
        var models: [Model]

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

    /// The chat as the API's messages: a reply that searched first has each search as a call and
    /// its result, then its answer. Rendered from the stored fields alone, so it's the same each time.
    static func messages(_ history: [ChatMessage]) -> [Message] {
        var calls = 0
        return history.flatMap { m -> [Message] in
            guard m.role == .assistant, let searches = m.searches, !searches.isEmpty else { return [message(m)] }
            let ids = searches.map { _ in calls += 1; return "call_\(calls)" }
            return searchMessages(searches, ids: ids, said: "") + [Message(role: "assistant", content: .text(m.content))]
        }
    }

    static func message(_ m: ChatMessage) -> Message {
        let images = m.images ?? []
        guard !images.isEmpty else { return Message(role: m.role.rawValue, content: .text(m.content)) }
        let parts = [Part(type: "text", text: m.content)]
            + images.map { Part(type: "image_url", image_url: .init(url: "data:image/jpeg;base64,\($0.base64EncodedString())")) }
        return Message(role: m.role.rawValue, content: .parts(parts))
    }

    /// The model's turn that called (anything it said, then its calls), then each result.
    static func searchMessages(_ searches: [WebSearch], ids: [String], said: String) -> [Message] {
        guard !searches.isEmpty else { return [] }
        let calls = zip(searches, ids).map { search, id in
            var arguments = ["query": search.query]
            arguments["topic"] = search.topic
            let json = (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return Call(id: id, function: .init(name: WebSearch.toolName, arguments: json))
        }
        return [Message(role: "assistant", content: said.isEmpty ? nil : .text(said), tool_calls: calls)]
            + zip(searches, ids).map { Message(role: "tool", content: .text($0.modelText), tool_call_id: $1) }
    }
}

// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
#if canImport(llama)
import llama
#endif

/// Whether a reasoning model thinks before answering. Gemma 4 and Qwen 3.5 only have thinking on or
/// off, so `low` and `high` both mean on; the cases stay because chats store them.
public enum Thinking: String, Sendable, CaseIterable, Codable {
    case off, low, high

    var isOn: Bool { self != .off }
}

/// Turns messages into a prompt, and the model's raw tokens back into thinking and answer text.
/// llama.cpp's C helper has no Jinja engine, so the models Lantern ships are written out here from
/// the Jinja in their GGUFs (`lantern-smoke <file> --template` prints it).
struct ChatTemplate {
    enum Format: String { case gemma4, qwen35 }

    let format: Format

    /// Some Gemma 4 templates (the 12B's; not E2B or E4B) open a reply with an empty thought
    /// channel when thinking is off. Without it in the prompt the model writes those tokens itself.
    /// Past replies get it too, though the Jinja leaves it out of history: it's what the cache
    /// holds, so a re-render (Retry, reopening a chat) still matches it token for token.
    let emptyThought: Bool

    #if canImport(llama)
    /// Nil for any model whose template isn't one of these.
    init?(model: OpaquePointer) {
        guard let raw = llama_model_chat_template(model, nil).map({ String(cString: $0) }) else { return nil }
        emptyThought = raw.contains("'<|channel>thought\\n<channel|>'")
        if raw.contains("<|turn>") {
            format = .gemma4
        } else if raw.contains("<|im_start|>"), raw.contains("<think>") {
            format = .qwen35
        } else {
            return nil
        }
    }
    #endif

    /// The end-of-generation token that closes a model turn the way the template does. A reply that
    /// ends on any other (e.g. Gemma's `<eos>`) can't be continued token-for-token.
    var turnEnd: String {
        switch format {
        case .gemma4: "<turn|>"
        case .qwen35: "<|im_end|>"
        }
    }

    func render(_ messages: [ChatMessage], thinking: Thinking) -> String {
        switch format {
        case .gemma4: gemma4(messages, thinking: thinking)
        case .qwen35: qwen35(messages, thinking: thinking)
        }
    }

    /// Whether a cache built with `old` can be extended for a request with `new`, token-for-token
    /// what a full render would give. Gemma's template drops earlier thinking from past turns, so a
    /// cache holding it no longer matches once thinking is on; Gemma can rewind, so it re-renders.
    /// Qwen's template drops it too, but Qwen can't rewind: re-rendering would mean reading the
    /// whole chat again, so its cache keeps each reply as it was streamed (thinking included) and
    /// only turns are appended. A full render happens only without a cache or saved state, or when
    /// the kept thinking has filled the context.
    func canContinue(from old: Thinking, to new: Thinking, keepingThinking: Bool = false) -> Bool {
        switch format {
        // Kept thinking (a cache that can't be cut back): the switch is in the system turn, so
        // only the same setting continues.
        case .gemma4: keepingThinking ? old.isOn == new.isOn : !old.isOn && !new.isOn
        case .qwen35: true  // thinking only changes the generation prompt, which comes after
        }
    }

    /// The text that follows a reply the model closed with `turnEnd` (not yet in the cache), through
    /// the next generation prompt. The turns are rendered as a full render would: user turns, and on
    /// a model that can't rewind, earlier replies (a stopped answer) as history.
    func renderContinuation(_ turns: [ChatMessage], thinking: Thinking) -> String {
        switch format {
        case .gemma4:
            turnEnd + "\n" + turns.map { gemmaTurn($0, thinking: thinking) }.joined() + gemmaModelStart(thinking)
        case .qwen35:
            turnEnd + "\n" + turns.map(qwenTurn).joined() + qwenGenerationPrompt(thinking)
        }
    }

    /// The start of a full render up to the end of a leading system message: the part every chat
    /// with the same system prompt shares. Nil if there's no system message.
    func renderSystemPrefix(_ messages: [ChatMessage], thinking: Thinking) -> String? {
        guard let system = messages.first, system.role == .system else { return nil }
        switch format {
        case .gemma4: return "<bos>" + gemmaSystem(system, thinking: thinking)
        case .qwen35: return qwenTurn(system)
        }
    }

    /// Starts the model's thoughts, where it writes that itself.
    var thoughtStart: String? { format == .gemma4 ? "<|channel>" : nil }

    /// Ends the model's thoughts; the answer follows.
    var thoughtEnd: String {
        switch format {
        case .gemma4: "<channel|>"
        case .qwen35: "</think>"
        }
    }

    /// Replaced by an image's tokens when a prompt with images is tokenized (`mtmd_default_marker`).
    static let mediaMarker = "<__media__>"

    /// A turn's text with a media marker per image in front, as llama-server places them. A turn
    /// without images is just its content, so text-only prompts are unchanged.
    private func content(_ m: ChatMessage) -> String {
        (m.images ?? []).map { _ in Self.mediaMarker + "\n" }.joined() + Self.defused(m.content)
    }

    private func gemmaTurn(_ m: ChatMessage, thinking: Thinking) -> String {
        if m.role == .system { return gemmaSystem(m, thinking: .off) }
        guard m.role == .assistant else { return "<|turn>\(m.role.rawValue)\n\(trim(content(m)))<turn|>\n" }
        // A reply that looked things up: each call and its result, then the answer, all in one model turn.
        // This is history being read again (the live cache keeps what it has), so a library search
        // is only what it found.
        let steps = ToolStep.steps(of: m).map { gemmaCall($0) + gemmaResponse($0, brief: true) }.joined()
        return gemmaModelStart(thinking) + steps + trim(content(m)) + "<turn|>\n"
    }

    /// The start of a model turn: the generation prompt, and how each past reply begins.
    private func gemmaModelStart(_ thinking: Thinking) -> String {
        "<|turn>model\n" + (emptyThought && !thinking.isOn ? "<|channel>thought\n<channel|>" : "")
    }

    /// The system turn: thinking switch, the prompt, then any tool declarations.
    private func gemmaSystem(_ system: ChatMessage, thinking: Thinking) -> String {
        "<|turn>system\n" + (thinking.isOn ? "<|think|>\n" : "") + trim(Self.defused(system.content))
            + (system.declaresLibrary ? gemmaLibraryDeclaration : "")
            + (system.declaresWebSearch ? gemmaWebSearchDeclaration : "") + "<turn|>\n"
    }

    // Gemma 4: a leading system message is its own turn; the template trims all content.
    private func gemma4(_ messages: [ChatMessage], thinking: Thinking) -> String {
        var out = "<bos>"
        var rest = messages[...]
        if let system = messages.first, system.role == .system {
            rest = rest.dropFirst()
            out += gemmaSystem(system, thinking: thinking)
        } else if thinking.isOn {
            out += "<|turn>system\n<|think|>\n<turn|>\n"
        }
        return out + rest.map { gemmaTurn($0, thinking: thinking) }.joined() + gemmaModelStart(thinking)
    }

    /// Gemma's own quote token: strings in declarations, calls and results are wrapped in it.
    private static let q = "<|\"|>"

    /// `web_search` as the template's `format_function_declaration` writes it.
    private var gemmaWebSearchDeclaration: String {
        let q = Self.q
        return "<|tool>declaration:\(WebSearch.toolName){description:\(q)\(WebSearch.toolDescription)\(q)"
            + ",parameters:{properties:{query:{description:\(q)\(WebSearch.queryDescription)\(q),type:\(q)STRING\(q)}"
            + ",topic:{description:\(q)\(WebSearch.topicDescription)\(q),enum:["
            + WebSearch.topics.map { "\(q)\($0)\(q)" }.joined(separator: ",") + "],type:\(q)STRING\(q)}}"
            + ",required:[\(q)query\(q)],type:\(q)OBJECT\(q)}}<tool|>"
    }

    /// `search_library` for a model on this device. One tool, whose results are passages rather than
    /// excerpts: a small model answers from what one call brings back.
    private var gemmaLibraryDeclaration: String {
        let q = Self.q
        return "<|tool>declaration:\(LibraryLookup.searchToolName){description:\(q)\(LibraryLookup.deviceDescription)\(q)"
            + ",parameters:{properties:{titles:{description:\(q)\(LibraryLookup.titlesDescription)\(q),type:\(q)STRING\(q)}}"
            + ",required:[\(q)titles\(q)],type:\(q)OBJECT\(q)}}<tool|>"
    }

    /// Arguments in the order the declaration lists them, as the template writes a call.
    private func gemmaCall(_ step: ToolStep) -> String {
        func call(_ name: String, _ arguments: [(String, String?)]) -> String {
            let list = arguments.compactMap { key, value in value.map { "\(key):\(Self.q)\(Self.defused($0))\(Self.q)" } }
            return "<|tool_call>call:\(name){\(list.joined(separator: ","))}<tool_call|>"
        }
        return switch step {
        case .web(let s): call(WebSearch.toolName, [("query", s.query), ("topic", s.topic)])
        case .library(let l) where l.isSearch: call(l.tool, [("titles", l.query ?? "")])
        case .library(let l): call(l.tool, [("id", l.id ?? ""), ("section", l.section)])
        }
    }

    private func gemmaResponse(_ step: ToolStep, brief: Bool = false) -> String {
        "<|tool_response>response:\(step.name){value:\(Self.q)\(Self.defused(step.text(brief: brief)))\(Self.q)}<tool_response|>"
    }

    /// Text that isn't the template's own (a question, a file, a web page, an article), with
    /// anything that reads as a control token broken by a zero-width space: the prompt is tokenized
    /// with its markup live, so a page or a file could otherwise end its turn and open one of its
    /// own. Broken rather than taken out, in one pass, so nothing can be pieced together by what's
    /// left, and a question about such markup still shows it.
    static func defused(_ text: String) -> String {
        guard text.contains("<") else { return text }
        return text.replacing(/<(?=\|[A-Za-z0-9_"]+\|?>|\/?[A-Za-z0-9_]+\|>|unused\d+>|\/?(?:bos|eos|pad|unk|mask|think|tool_call|tool_response|start_of_turn|end_of_turn|__media__)>)/,
                              with: "<\u{200B}")
    }

    /// Qwen 3.5 (ChatML): every content trimmed; a past reply is just its answer (the template
    /// drops the thinking of replies before the last question, and Lantern's messages always end
    /// with one), after any searches it ran, each its own call and result turns. No BOS.
    private func qwenTurn(_ m: ChatMessage) -> String {
        if m.role == .system, m.declaresWebSearch {
            let prompt = trim(m.content)
            return "<|im_start|>system\n" + qwenWebSearchDeclaration + (prompt.isEmpty ? "" : "\n\n" + prompt) + "<|im_end|>\n"
        }
        let searches = m.role == .assistant ? (m.searches ?? []).map {
            "<|im_start|>assistant\n" + qwenCall($0) + "<|im_end|>\n" + qwenResponseTurn($0.modelText)
        }.joined() : ""
        return searches + "<|im_start|>\(m.role.rawValue)\n\(trim(Self.defused(m.content)))<|im_end|>\n"
    }

    /// The tools block Qwen's template opens the system turn with, `web_search` as `tojson` writes it.
    private var qwenWebSearchDeclaration: String {
        func json(_ s: String) -> String {
            String(decoding: try! JSONEncoder().encode(s), as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
        }
        let tool = "{\"type\": \"function\", \"function\": {\"name\": \(json(WebSearch.toolName)), \"description\": \(json(WebSearch.toolDescription)), "
            + "\"parameters\": {\"type\": \"object\", \"properties\": {\"query\": {\"type\": \"string\", \"description\": \(json(WebSearch.queryDescription))}, "
            + "\"topic\": {\"type\": \"string\", \"enum\": [" + WebSearch.topics.map(json).joined(separator: ", ")
            + "], \"description\": \(json(WebSearch.topicDescription))}}, "
            + "\"required\": [\"query\"]}}}"
        return "# Tools\n\nYou have access to the following functions:\n\n<tools>\n" + tool + "\n</tools>"
            + "\n\nIf you choose to call a function ONLY reply in the following format with NO suffix:\n\n<tool_call>\n<function=example_function_name>\n<parameter=example_parameter_1>\nvalue_1\n</parameter>\n<parameter=example_parameter_2>\nThis is the value for the second parameter\nthat can span\nmultiple lines\n</parameter>\n</function>\n</tool_call>\n\n<IMPORTANT>\nReminder:\n- Function calls MUST follow the specified format: an inner <function=...></function> block must be nested within <tool_call></tool_call> XML tags\n- Required parameters MUST be specified\n- You may provide optional reasoning for your function call in natural language BEFORE the function call, but NOT after\n- If there is no function call available, answer the question like normal with your current knowledge and do not tell the user about function calls\n</IMPORTANT>"
    }

    private func qwenCall(_ search: WebSearch) -> String {
        let topic = search.topic.map { "<parameter=topic>\n\($0)\n</parameter>\n" } ?? ""
        return "<tool_call>\n<function=\(WebSearch.toolName)>\n<parameter=query>\n\(search.query)\n</parameter>\n"
            + topic + "</function>\n</tool_call>"
    }

    /// A search's result, as the user turn the template wraps tool results in.
    private func qwenResponseTurn(_ result: String) -> String {
        "<|im_start|>user\n<tool_response>\n\(trim(Self.defused(result)))\n</tool_response><|im_end|>\n"
    }

    /// Qwen 3.5 thinks only when asked (`enable_thinking`); otherwise the prompt closes an empty
    /// think block for it.
    private func qwenGenerationPrompt(_ thinking: Thinking) -> String {
        "<|im_start|>assistant\n" + (thinking.isOn ? "<think>\n" : "<think>\n\n</think>\n\n")
    }

    private func qwen35(_ messages: [ChatMessage], thinking: Thinking) -> String {
        messages.map(qwenTurn).joined() + qwenGenerationPrompt(thinking)
    }

    // MARK: - Tool calls while generating

    /// The tokens that open and close a tool call in the model's output.
    var toolCallStart: String { format == .gemma4 ? "<|tool_call>" : "<tool_call>" }
    var toolCallEnd: String { format == .gemma4 ? "<tool_call|>" : "</tool_call>" }

    /// The call in what came between `toolCallStart` and `toolCallEnd`, or nil if it isn't one of
    /// the tools, or lacks what the tool needs.
    func step(inCall text: String) -> ToolStep? {
        let name = switch format {
        case .gemma4: text.firstMatch(of: /call:\s*(?<n>\w+)/)?.output.n  // call:web_search{query:<|"|>…<|"|>}
        case .qwen35: text.firstMatch(of: /<function=(?<n>\w+)>/)?.output.n  // <function=web_search> <parameter=query> … </parameter>
        }
        switch name.map(String.init) {
        case WebSearch.toolName: return argument("query", in: text).map { .web(WebSearch(query: $0, topic: argument("topic", in: text))) }
        case LibraryLookup.searchToolName: return (argument("titles", in: text) ?? argument("query", in: text)).map { .library(.search($0)) }
        case LibraryLookup.readToolName:
            // Only a Mac's models are offered it. A Gemma that makes it up wants that article.
            if format == .gemma4 {
                return argument("id", in: text).map { .library(.search(($0.split(separator: "/").last.map(String.init) ?? $0).replacingOccurrences(of: "_", with: " "))) }
            }
            return argument("id", in: text).map { .library(.read($0, section: argument("section", in: text))) }
        default: return nil
        }
    }

    /// An argument of a call, as written; nil when it's missing or empty.
    private func argument(_ name: String, in text: String) -> String? {
        // Gemma writes several as a list now and then: titles:[<|"|>Burn<|"|>,<|"|>Blister<|"|>]
        if format == .gemma4, let list = try? Regex("\\b\(name):\\s*\\[([\\s\\S]*?)\\]", as: (Substring, Substring).self),
           let found = text.firstMatch(of: list) {
            let items = String(found.output.1).replacingOccurrences(of: Self.q, with: "\"").split(separator: "\"")
                .map { trim(String($0)) }.filter { !$0.isEmpty && $0 != "," }
            if !items.isEmpty { return items.joined(separator: ", ") }
        }
        let patterns = switch format {
        case .gemma4: ["\\b\(name):<\\|\"\\|>([\\s\\S]*?)<\\|\"\\|>", "\\b\(name):\\s*\"([^\"]*)\""]
        case .qwen35: ["<parameter=\(name)>([\\s\\S]*?)</parameter>"]
        }
        for pattern in patterns {
            guard let regex = try? Regex(pattern, as: (Substring, Substring).self), let found = text.firstMatch(of: regex) else { continue }
            let value = trim(String(found.output.1))
            if !value.isEmpty { return value }
        }
        return nil
    }

    /// What follows a finished call (the model's output ends with `toolCallEnd`): the result, then
    /// whatever lets the model carry on with its reply. Gemma continues the same turn (into a
    /// fresh thought when thinking); Qwen closes its turn, gets the result as a user turn and
    /// starts a new reply, as its template renders tool results.
    func renderToolResult(_ step: ToolStep, thinking: Thinking) -> String {
        switch format {
        case .gemma4: gemmaResponse(step) + (thinking.isOn ? "<|channel>thought\n" : "")
        case .qwen35: "<|im_end|>\n" + qwenResponseTurn(step.modelText) + qwenGenerationPrompt(thinking)
        }
    }

    private func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    func makeParser(thinking: Thinking) -> OutputParser {
        // Qwen's prompt opens the think block itself, so its output starts inside it.
        OutputParser(format: format, thinking: format == .qwen35 && thinking.isOn)
    }

    /// The parser for the model's output after a tool result (`renderToolResult`), which opens a
    /// thought for it when thinking.
    func makeParserAfterToolResult(thinking: Thinking) -> OutputParser {
        OutputParser(format: format, thinking: thinking.isOn)
    }
}

/// Sorts the model's output into thinking and answer. Marker tokens arrive as whole pieces, so each
/// can be matched exactly.
struct OutputParser {
    enum Piece { case thinking(String), text(String) }

    private let format: ChatTemplate.Format
    private var inThinking: Bool
    /// What a marker is followed by that isn't part of either channel (Gemma's "thought\n" after
    /// `<|channel>`, Qwen's blank line after `</think>`); this is what's left to skip.
    private var skip = Substring()

    init(format: ChatTemplate.Format, thinking: Bool = false) {
        self.format = format
        inThinking = thinking
    }

    /// `marker` is a control or user-defined token. Control tokens and `<|…|>`-style markers are
    /// never shown; any other user-defined token is ordinary text in some vocabularies (Gemma's
    /// `<table>`), so it is.
    mutating func consume(_ piece: String, marker: Bool, control: Bool) -> Piece? {
        if marker {
            switch (format, piece) {
            case (.gemma4, "<|channel>"):
                inThinking = true
                skip = "thought\n"
                return nil
            case (.qwen35, "<think>"):
                inThinking = true
                skip = "\n"
                return nil
            case (.gemma4, "<channel|>"):
                inThinking = false
                skip = ""
                return nil
            case (.qwen35, "</think>"):
                inThinking = false
                skip = "\n\n"
                return nil
            default:
                if control || piece.hasPrefix("<|") || piece.hasSuffix("|>") { return nil }
            }
        }
        var text = Substring(piece)
        while let c = skip.first, let t = text.first, c == t {
            skip.removeFirst()
            text.removeFirst()
        }
        if !text.isEmpty { skip = "" }
        if text.isEmpty { return nil }
        return inThinking ? .thinking(String(text)) : .text(String(text))
    }
}

#if canImport(llama)
extension LlamaModel {
    /// The raw Jinja template from the GGUF, for checking the hand-written formats against.
    public static func rawTemplate(path: String) -> String? {
        var mp = llama_model_default_params()
        mp.vocab_only = true
        guard let m = llama_model_load_from_file(path, mp) else { return nil }
        defer { llama_model_free(m) }
        return llama_model_chat_template(m, nil).map { String(cString: $0) }
    }

    /// The hand-written template's full render of `messages` and its system prefix, for checking
    /// against the model's Jinja (`lantern-smoke <file> --render`). Nil if the format is unknown.
    public static func renderedPrompt(
        path: String, _ messages: [ChatMessage], thinking: Thinking
    ) -> (prompt: String, systemPrefix: String?)? {
        var mp = llama_model_default_params()
        mp.vocab_only = true
        guard let m = llama_model_load_from_file(path, mp) else { return nil }
        defer { llama_model_free(m) }
        guard let template = ChatTemplate(model: m) else { return nil }
        return (template.render(messages, thinking: thinking), template.renderSystemPrefix(messages, thinking: thinking))
    }
}
#endif

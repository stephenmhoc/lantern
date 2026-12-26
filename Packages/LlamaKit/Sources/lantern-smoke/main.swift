// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import LlamaKit

// The models end to end, through the wrapper the app uses. Greedy, so runs can be compared.
//
// lantern-smoke <model.gguf> [--think] [--stop] [--draft <mtp.gguf>] [prompt]
//     Two turns, so the second shows whether the cache was extended. --stop first stops a reply
//     after 10 pieces and checks the next one still runs in full. --draft drafts with the MTP
//     model (mtp-gemma-4-*-it.gguf); the output must not change.
// lantern-smoke <model.gguf> --state [--retry-first] [--think] [--draft <mtp.gguf>]
//     Saved state: the chat reopened after a reload, retried, continued after a stopped reply,
//     and a new chat, none of which may read the chat again. --retry-first also retries the first
//     answer with the cache live and after a reload: the reload must read the chat again (a
//     restored state holds only the last window of the sliding-window layers) and give the same answer.
// lantern-smoke <model.gguf> --mmproj <mmproj.gguf> --image <file>
//     Asks about an image, then a follow-up, then a retry: the image must be encoded once.
// lantern-smoke <model.gguf> --search [--think]
//     Declares web search and answers the model's calls with Tavily (TAVILY_API_KEY), as the app
//     does: a question that needs a search, a follow-up that must append to the cache with the
//     searches in its history, one needing none, and a reload from the saved state.
// lantern-smoke <model.gguf> --library <lantern-zim> --zims <folder> --questions <file> [--closed] [--warm]
//     The library on a device (scripts/device-library-eval.sh): every question in a new chat, with
//     the app's own tool, budget and prompt. --closed: without the library, to compare. --warm:
//     the app's sampling instead of greedy.
// lantern-smoke <model.gguf> --render
//     The hand-written template's renders as JSON lines, to compare with the GGUF's Jinja.
//
// How the model is loaded, as `CatalogModel.options` does: --lazy and --f16.
let args = Array(CommandLine.arguments.dropFirst().dropFirst())
guard CommandLine.arguments.count > 1 else {
    print("usage: lantern-smoke <model.gguf> [--lazy] [--f16] [--draft <mtp.gguf>] [--think] [--stop] [prompt]")
    print("       lantern-smoke <model.gguf> --state [--retry-first] | --search | --render | --mmproj <mmproj.gguf> --image <file>")
    exit(2)
}
let path = CommandLine.arguments[1]
func value(after flag: String) -> String? {
    args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
}
if args.contains("--render") {
    // Renders a few conversations with the hand-written template, as JSON lines, for comparing
    // against the GGUF's Jinja (enable_thinking = thinking, add_generation_prompt = true).
    let sys = ChatMessage(role: .system, content: "  You are Lantern.\nToday is Monday.  ")
    let cases: [[ChatMessage]] = [
        [.init(role: .user, content: "Hi")],
        [sys, .init(role: .user, content: " What's 2+2? \n")],
        [sys, .init(role: .user, content: "One"), .init(role: .assistant, content: "\nFirst answer.\n"),
         .init(role: .user, content: "Two"), .init(role: .assistant, content: "Second <b>answer</b>"),
         .init(role: .user, content: "<file name=\"a.txt\">x\ny</file>\n\nThree")],
        // Web search declared, and a past reply that searched twice (one failed), then answered.
        [ChatMessage(role: .system, content: sys.content, tools: [WebSearch.toolName]), .init(role: .user, content: "Ferry?")],
        [ChatMessage(role: .system, content: sys.content, tools: [WebSearch.toolName]), .init(role: .user, content: "Ferry?"),
         .init(role: .assistant, content: " The next one is at 5:30. ", searches: [
            WebSearch(query: "Bainbridge ferry", results: [.init(title: "Schedule", url: "https://wsdot.com/a", content: "5:30 PM\n6:20 PM")]),
            WebSearch(query: "ferry delays", error: "The search took too long."),
            WebSearch(query: "ferry news today", topic: "news", results: [
                .init(title: "Ferry back", url: "https://news.example/f", content: "Service resumed.", published: "Nov 22, 2026")]),
         ]),
         .init(role: .user, content: "And after that?")],
    ]
    for messages in cases {
        for thinking in [Thinking.off, .high] {
            guard let r = LlamaModel.renderedPrompt(path: path, messages, thinking: thinking) else { exit(1) }
            // As the Jinja takes them: a reply's searches as its call turns and tool results, ahead of it.
            let jinja: [[String: Any]] = messages.flatMap { m -> [[String: Any]] in
                (m.searches ?? []).flatMap { search -> [[String: Any]] in [
                    ["role": "assistant", "content": "", "tool_calls": [["function": ["name": WebSearch.toolName, "arguments": search.topic.map { ["query": search.query, "topic": $0] } ?? ["query": search.query]]]]],
                    ["role": "tool", "content": search.modelText],
                ] } + [["role": m.role.rawValue, "content": m.content]]
            }
            let json: [String: Any] = [
                "messages": jinja, "tools": messages.first?.declaresWebSearch == true,
                "toolDescription": WebSearch.toolDescription, "queryDescription": WebSearch.queryDescription,
                "topicDescription": WebSearch.topicDescription, "topics": WebSearch.topics,
                "thinking": thinking != .off, "prompt": r.prompt, "systemPrefix": r.systemPrefix ?? NSNull(),
            ]
            print(String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self))
        }
    }
    exit(0)
}
let firstPrompt = args.enumerated().first { !$0.element.hasPrefix("--") && ($0.offset == 0 || !["--mmproj", "--image", "--draft", "--library", "--zims", "--questions"].contains(args[$0.offset - 1])) }?.element ?? "In two sentences: how do I purify water if the power is out?"
let thinking: Thinking = args.contains("--think") ? .low : .off
let sampling = args.contains("--warm") ? Sampling(temperature: 1, topK: 64, topP: 0.95) : Sampling(temperature: 0, topK: 40, topP: 0.95)
var options = ModelOptions(
    lazyEmbeddings: args.contains("--lazy"), f16Cache: args.contains("--f16"), draftModel: value(after: "--draft"))
let system = ChatMessage(role: .system, content: "You are Lantern, a helpful assistant. This conversation began on Sunday, November 22, 2026.")

struct Reply {
    var text = ""
    var thinking = ""
    var stats = GenerationStats()
    var firstToken = 0.0
    var searches: [WebSearch] = []
}

/// Returns the answer; stops reading after `stopAfter` pieces if given.
@MainActor func ask(
    _ model: LlamaModel, _ history: [ChatMessage], stopAfter: Int? = nil, checkpoint: URL? = nil, quiet: Bool = false,
    maxTokens: Int? = nil, search: (@Sendable (WebSearch) async -> WebSearch)? = nil
) async throws -> Reply {
    var reply = Reply()
    var pieces = 0
    let start = Date()
    for try await event in model.generate(
        history, sampling: sampling, thinking: thinking, maxTokens: maxTokens ?? (thinking == .off ? 1500 : 3500), checkpoint: checkpoint,
        search: search)
    {
        switch event {
        case .searching(let q): print("\n[searching “\(q)”]", terminator: "")
        case .searched(let s):
            reply.searches.append(s)
            print("\n[\(s.results.count) results, topic \(s.topic ?? "none"), dated \(s.results.compactMap(\.published))]", terminator: "")
            print("[\(s.results.count) results\(s.error.map { ", error: \($0)" } ?? "")]")
        case .looking, .looked: break  // a Mac's library only
        case .reading(let p): if !quiet { print(String(format: "[reading %.0f%%]", p * 100), terminator: "") }
        case .thinking(let t):
            if reply.firstToken == 0 { reply.firstToken = Date().timeIntervalSince(start) }
            if !quiet { print("\u{1B}[2m\(t)\u{1B}[0m", terminator: "") }
            reply.thinking += t
        case .text(let t):
            if reply.firstToken == 0 { reply.firstToken = Date().timeIntervalSince(start) }
            if !quiet { print(t, terminator: "") }
            reply.text += t
        case .done(let s):
            reply.stats = s
            let drafted = s.draftedTokens > 0 ? String(format: ", drafts %d/%d kept", s.acceptedDraftTokens, s.draftedTokens) : ""
            print(String(format: "%@[%d prompt tokens (%d reused%@) first token %.2fs; %d tokens at %.1f tok/s, %@%@; footprint %@]",
                         quiet ? "" : "\n", s.promptTokens, s.reusedTokens, s.restored ? ", restored" : "", reply.firstToken,
                         s.generatedTokens, s.tokensPerSecond, s.stopReason.rawValue, drafted, MemoryStats.gb(MemoryStats.footprintBytes)))
        }
        fflush(stdout)
        pieces += 1
        if let stopAfter, pieces >= stopAfter {
            print("\n[stopped]")
            break
        }
    }
    return reply
}

@MainActor func load() throws -> LlamaModel {
    let start = Date()
    let model = try LlamaModel(path: path, options: options)
    print("loaded \(MemoryStats.gb(model.sizeBytes)) in \(String(format: "%.1f", Date().timeIntervalSince(start)))s,",
          "template: \(model.templateName), can rewind: \(model.canRewind), drafter: \(model.hasDrafter), footprint \(MemoryStats.gb(MemoryStats.footprintBytes))")
    return model
}

@MainActor func check(_ what: String, _ ok: Bool) {
    print("\(ok ? "PASS" : "FAIL"): \(what)")
    if !ok { exit(1) }
}


if let helper = value(after: "--library"), let folder = value(after: "--zims"), let file = value(after: "--questions") {
    try await LibraryEval.run(helper: helper, folder: folder, questions: URL(fileURLWithPath: file))
    exit(0)
}

let second = thinking == .off ? "Now say it in one short sentence. Use an emoji." : "Thanks. Which one is quickest?"

if let projector = value(after: "--mmproj"), let imagePath = value(after: "--image") {
    let image = try Data(contentsOf: URL(fileURLWithPath: imagePath))
    do {
        let model = try load()
        let start = Date()
        try await model.loadVision(projector: projector)
        print(String(format: "vision loaded in %.1fs, footprint %@", Date().timeIntervalSince(start), MemoryStats.gb(MemoryStats.footprintBytes)))
        var history = [system, ChatMessage(role: .user, content: "What is in this picture? One sentence.", images: [image])]
        print("> (image) \(history[1].content)")
        let first = try await ask(model, history)
        check("the image was read", first.stats.promptTokens > 100 && !first.text.isEmpty)
        history.append(.init(role: .assistant, content: first.text))
        history.append(.init(role: .user, content: "What colours stand out? Answer briefly."))
        print("> \(history.last!.content)")
        let next = try await ask(model, history)
        check("the follow-up reused the image", next.stats.reusedTokens >= first.stats.promptTokens)
        print("> (retry)")
        let again = try await ask(model, history)
        check("the retry reused the image", again.stats.reusedTokens >= first.stats.promptTokens)
        print("> (no vision) counting")
        let counted = await model.countTokens(history)
        check("counting includes the image", counted >= first.stats.promptTokens - 20)
    }
    exit(0)
}
if args.contains("--search") {
    // The app's on-device search: Tavily, three results of up to 700 characters each.
    @Sendable func tavily(_ asked: WebSearch) async -> WebSearch {
        let query = asked.query
        guard let key = ProcessInfo.processInfo.environment["TAVILY_API_KEY"] else {
            return WebSearch(query: query, error: "No TAVILY_API_KEY.")
        }
        var request = URLRequest(url: URL(string: "https://api.tavily.com/search")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query, "max_results": 3, "topic": asked.wantsNews ? "news" : "general"])
        struct Found: Decodable { struct Item: Decodable { let title: String?; let url: String; let content: String?; let published_date: String? }; let results: [Item]? }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let found = try? JSONDecoder().decode(Found.self, from: data) else { return WebSearch(query: query, error: "The search failed.") }
        return WebSearch(query: query, results: (found.results ?? []).map {
            .init(title: $0.title ?? $0.url, url: $0.url, content: WebSearch.excerpt($0.content ?? "", limit: 700),
                  published: WebSearch.day(fromHTTPDate: $0.published_date))
        })
    }
    let question = firstPrompt.hasPrefix("In two sentences: how do I purify") ? "What's the weather forecast for Seattle tomorrow?" : firstPrompt
    let tooled = ChatMessage(role: .system, content: system.content, tools: [WebSearch.toolName])
    let checkpoint = URL.temporaryDirectory.appending(path: "lantern-smoke-\(getpid())")
    defer { try? FileManager.default.removeItem(at: checkpoint) }
    var history = [tooled, ChatMessage(role: .user, content: question)]
    var follow = Reply()
    do {
        let model = try load()
        print("> \(question)")
        let first = try await ask(model, history, checkpoint: checkpoint, search: tavily)
        check("it searched", !first.searches.isEmpty && first.searches.allSatisfy { $0.error == nil })
        check("it answered after searching", !first.text.isEmpty)
        history += [.init(role: .assistant, content: first.text, searches: first.searches),
                    .init(role: .user, content: "Summarise that in one sentence.")]
        print("> \(history.last!.content)")
        follow = try await ask(model, history, checkpoint: checkpoint, search: tavily)
        if !(model.canRewind && thinking != .off) {  // Gemma re-renders with thinking on
            check("the follow-up appended to the cache, searches included", follow.stats.reusedTokens >= first.stats.promptTokens)
        }
        // Not saved (no checkpoint): the follow-up's state stays the latest for the reload below.
        history += [.init(role: .assistant, content: follow.text, searches: follow.searches),
                    .init(role: .user, content: "What is 12 times 12?")]
        print("> What is 12 times 12?")
        let plain = try await ask(model, history, search: tavily)
        check("arithmetic needs no search", plain.searches.isEmpty)
    }
    if !(thinking != .off && path.lowercased().contains("gemma")) {
        // Reopened: the last question from the follow-up's saved state, without reading the chat.
        let model = try load()
        print("> (reloaded) \(history.last!.content)")
        let again = try await ask(model, history, checkpoint: checkpoint, quiet: true, search: tavily)
        check("the saved state with searches was restored", again.stats.restored && again.stats.reusedTokens > 0)
    }
    exit(0)
}
if args.contains("--state") {
    let checkpoint = URL.temporaryDirectory.appending(path: "lantern-smoke-\(getpid())")
    defer { try? FileManager.default.removeItem(at: checkpoint) }
    var history = [system, ChatMessage(role: .user, content: firstPrompt)]
    var expected = Reply()
    var firstReply = Reply()
    do {
        let model = try load()
        await model.prepare([system], thinking: thinking, checkpoint: checkpoint)
        print("\n> \(firstPrompt)")
        firstReply = try await ask(model, history, checkpoint: checkpoint, quiet: true)
        check("first turn continued the primed system prompt", firstReply.stats.reusedTokens > 0)
        history.append(.init(role: .assistant, content: firstReply.text))
        print("> \(second)")
        expected = try await ask(model, history + [.init(role: .user, content: second)], checkpoint: checkpoint, quiet: true)
        if !(model.canRewind && thinking != .off) {  // Gemma re-renders with thinking on
            check("second turn appended", expected.stats.reusedTokens > firstReply.stats.promptTokens)
        }
        if args.contains("--retry-first") {
            print("> (retry of the first answer, cache live)")
            let live = try await ask(model, history.dropLast(), quiet: true)
            check("a retry of the first answer, cache live, gives the same answer", live.text == firstReply.text)
        }
    }
    do {
        // A fresh load, as after the app was closed: the chat is reopened from the second turn's
        // checkpoint, then retried from the first turn's.
        let model = try load()
        if model.canRewind && thinking != .off {
            print("(this model re-renders with thinking on, so nothing is saved for it)")
        } else {
            // States used to sit in the chat's directory itself; now each model has its own. The
            // ones saved above are adopted into a model directory and reopened from there.
            let legacy = checkpoint
            let checkpoint = legacy.appending(path: "model")
            model.adoptLegacyState(from: legacy, into: checkpoint)
            let full = history + [.init(role: .user, content: second), .init(role: .assistant, content: expected.text)]
            await model.prepare(full, thinking: thinking, checkpoint: checkpoint)
            check("reopening the chat loaded its state", model.tokensInContext > 0)
            let left = ((try? FileManager.default.contentsOfDirectory(atPath: legacy.path)) ?? []).filter { $0 != "model" }
            check("the legacy state was adopted, nothing left behind", left.isEmpty
                  && FileManager.default.fileExists(atPath: checkpoint.appending(path: "latest.json").path))
            if args.contains("--retry-first") {
                // Retry of the first (long) answer after a reload: the cache is cut back by a whole reply.
                print("> (retry of the first answer, after restoring)")
                let again = try await ask(model, history.dropLast(), quiet: true)
                check("a retry of the first answer, after restoring, gives the same answer", again.text == firstReply.text)
                exit(0)
            }
            print("> (retry) \(second)")
            let retried = try await ask(model, history + [.init(role: .user, content: second)], checkpoint: checkpoint, quiet: true)
            check("retry didn't re-read the chat", retried.stats.reusedTokens > firstReply.stats.promptTokens)
            if !model.canRewind {
                check("retry restored the turn before", retried.stats.restored)
                check("retry after restore is byte-identical", retried.text == expected.text && retried.thinking == expected.thinking)
            }
            print("> (stopped, then) Thanks. And in French?")
            let stopped = try await ask(model, history + [.init(role: .user, content: "Count slowly from 1 to 50.")],
                                        stopAfter: 6, checkpoint: checkpoint, quiet: true)
            var after = history + [.init(role: .user, content: "Count slowly from 1 to 50.")]
            if !stopped.text.isEmpty { after.append(.init(role: .assistant, content: stopped.text)) }
            after.append(.init(role: .user, content: "Thanks. Now the water answer again, in French."))
            let next = try await ask(model, after, checkpoint: checkpoint, quiet: true)
            check("a message after a stopped reply didn't re-read the chat", next.stats.reusedTokens >= firstReply.stats.promptTokens)
            print("> (new chat) What is 17 * 23?")
            // The first chat started from nothing snapshots the system prompt (a model that can
            // rewind just keeps the shared prefix); the next one starts from it.
            _ = try await ask(model, [system, .init(role: .user, content: "What is 17 * 23? Answer briefly.")], quiet: true)
            print("> (another new chat) Name a primary colour.")
            let other = try await ask(model, [system, .init(role: .user, content: "Name a primary colour.")], quiet: true)
            check("a new chat reused the system prompt", other.stats.reusedTokens > 0)
        }
    }
    exit(0)
}

// Scoped so the model is freed before exit; llama.cpp's Metal teardown asserts on live resources.
do {
    let model = try load()
    if args.contains("--stop") {
        print("\n> (stopping after 10 pieces) \(firstPrompt)")
        _ = try await ask(model, [.init(role: .user, content: firstPrompt)], stopAfter: 10)
    }
    var history: [ChatMessage] = []
    for prompt in [firstPrompt, second] {
        print("\n> \(prompt)")
        history.append(.init(role: .user, content: prompt))
        history.append(.init(role: .assistant, content: try await ask(model, history).text))
    }
}

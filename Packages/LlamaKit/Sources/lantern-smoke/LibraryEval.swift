// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import LlamaKit

/// Can a device's Gemma use the library? Each question of a file in a chat of its own, answered with
/// the tool, the budget and the loop the app uses, from real archives (`lantern-zim` reads them).
/// A question that needs the library has `find` (words of an article's title that would do) and
/// `say` (words of a right answer); one without `find` shouldn't look anything up; one marked
/// `beyond` isn't in the library: looking is fine, and it should still be answered.
@MainActor enum LibraryEval {
    struct Question: Decodable {
        let q: String
        /// Asked next in the same chat, and graded instead of `q`.
        var then: String?
        var beyond: Bool?
        var find: [String]?
        var say: [String]?
    }

    /// `lantern-zim`, asked one thing at a time.
    final class Helper: @unchecked Sendable {
        private let process = Process()
        private let input = Pipe(), output = Pipe()
        private let queue = DispatchQueue(label: "zim")
        private var buffer = Data()

        init(_ path: String, folder: String) throws {
            process.executableURL = URL(fileURLWithPath: path)
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            _ = call("open", ["folder": folder, "settle": 0])
        }

        func call(_ method: String, _ params: [String: Any]) -> [String: Any] {
            queue.sync {
                let line = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
                input.fileHandleForWriting.write(line + Data([10]))
                while true {
                    if let end = buffer.firstIndex(of: 10) {
                        let answer = Data(buffer[..<end])
                        buffer = Data(buffer[(end + 1)...])
                        let object = (try? JSONSerialization.jsonObject(with: answer)) as? [String: Any] ?? [:]
                        return object["result"] as? [String: Any] ?? object
                    }
                    let more = output.fileHandleForReading.availableData
                    if more.isEmpty { return [:] }
                    buffer += more
                }
            }
        }
    }

    /// One reply, as the app makes it: its text, its searches, seconds to the first word.
    private static func answer(_ chat: [ChatMessage], helper: Helper, model: LlamaModel) async throws
        -> (String, [LibraryLookup], Double, GenerationStats)
    {
        let asking = LibraryLookup.question(in: chat)
        let start = Date()
        var lookups: [LibraryLookup] = [], text = "", first = 0.0, stats = GenerationStats()
        for try await event in model.generate(
            chat, sampling: sampling, thinking: thinking, maxTokens: 900,
            lookUp: { asked, room in
                var asked = asked
                let answer = helper.call("passages", ["query": asked.query ?? "", "question": asking, "length": min(room, LibraryLookup.passageLength)])
                asked.results = (answer["results"] as? [[String: Any]] ?? []).map {
                    .init(id: $0["id"] as? String ?? "", title: $0["title"] as? String ?? "", source: $0["source"] as? String ?? "",
                          excerpt: $0["excerpt"] as? String ?? "")
                }
                return asked
            })
        {
            switch event {
            case .looked(let l):
                lookups.append(l)
                if args.contains("--queries") { return (text, lookups, first, stats) }
            case .text(let t):
                if first == 0 { first = Date().timeIntervalSince(start) }
                text += t
            case .done(let s): stats = s
            default: break
            }
        }
        return (text, lookups, first, stats)
    }

    /// Numbers in an answer that none of the passages (or the question) has: made up, or remembered.
    private static func ungrounded(_ text: String, in lookups: [LibraryLookup], question: String) -> [String] {
        func numbers(_ s: String) -> Set<String> {
            // Not a list's own numbering.
            Set(s.replacing(/(?m)^\s*\d+\.\s/, with: "").matches(of: /\d+(?:[.,]\d+)*/).map { String($0.output).replacingOccurrences(of: ",", with: "") })
        }
        let read = numbers(lookups.flatMap(\.results).map(\.excerpt).joined(separator: " ") + " " + question)
        return numbers(text).subtracting(read).sorted()
    }

    static func run(helper path: String, folder: String, questions file: URL) async throws {
        let questions = try JSONDecoder().decode([Question].self, from: Data(contentsOf: file))
        let helper = try Helper(path, folder: folder)
        let model = try load()
        let closed = args.contains("--closed")
        let system = ChatMessage(role: .system, content: """
            You are Lantern, a helpful assistant running privately on the user's own device. This \
            conversation began on Saturday, December 26, 2026. Answer clearly and concisely, and \
            use lists or numbered steps when they make an answer easier to follow.
            """, tools: closed ? [] : [LibraryLookup.searchToolName])
        var answered = 0, grounded = 0, looked = 0, found = 0, right = 0, needed = 0, quiet = 0, others = 0, saidRight = 0, saidAsked = 0, past = 0, pastRight = 0
        for question in questions {
            let start = Date()
            var chat = [system, ChatMessage(role: .user, content: question.q)]
            if let then = question.then {
                let (text, lookups, _, _) = try await answer(chat, helper: helper, model: model)
                chat += [ChatMessage(role: .assistant, content: text, lookups: lookups), ChatMessage(role: .user, content: then)]
            }
            let (text, lookups, first, stats) = try await answer(chat, helper: helper, model: model)
            let titles = lookups.flatMap(\.results).map { $0.title.lowercased() }
            let said = question.say.map { words in words.contains { text.lowercased().contains($0) } } ?? true
            var marks: [String] = []
            if let find = question.find {
                needed += 1
                let hit = titles.contains { t in find.contains { t.contains($0) } }
                if !lookups.isEmpty { looked += 1 } else if !closed { marks.append("DIDN'T LOOK") }
                if hit { found += 1 } else if !lookups.isEmpty { marks.append("WRONG ARTICLES") }
                if said { right += 1 } else { marks.append("ANSWER MISSES") }
            } else if question.beyond == true {
                past += 1
                if said { pastRight += 1 } else { marks.append("ANSWER MISSES") }
            } else {
                others += 1
                if lookups.isEmpty || question.then != nil { quiet += 1 } else { marks.append("LOOKED FOR NOTHING") }
                if question.say != nil { saidAsked += 1; if said { saidRight += 1 } else { marks.append("ANSWER MISSES") } }
            }
            print("\n\(marks.isEmpty ? "ok  " : "MISS") \(question.q)\(question.then.map { " → " + $0 } ?? "")  \(marks.joined(separator: ", "))")
            if !closed, !lookups.isEmpty {
                answered += 1
                let made = ungrounded(text, in: lookups, question: question.q + " " + (question.then ?? ""))
                if made.isEmpty { grounded += 1 } else { print("     numbers not in what it read: \(made.joined(separator: " "))") }
            }
            if let odds = stats.lookupOdds { print(String(format: "     odds of a search %.4f", odds)) }
            for l in lookups { print("     “\(l.query ?? "")” → \(l.results.map(\.title).joined(separator: " | "))\(l.error.map { " error: \($0)" } ?? "")") }
            print(String(format: "     %d prompt tokens, first word %.1fs, %d tokens at %.0f tok/s, %.1fs", stats.promptTokens, first,
                         stats.generatedTokens, stats.tokensPerSecond, Date().timeIntervalSince(start)))
            if args.contains("--answers") { print(text.split(separator: "\n").map { "     | \($0)" }.joined(separator: "\n")) }
            fflush(stdout)
        }
        print("\nRESULT \(closed ? "closed book" : "library"): looked \(looked)/\(needed), right article \(found)/\(needed), answer has it \(right)/\(needed);",
              "every number from the library \(grounded)/\(answered);", "left alone \(quiet)/\(others), those answers right \(saidRight)/\(saidAsked); beyond the library, answered \(pastRight)/\(past); footprint \(MemoryStats.gb(MemoryStats.footprintBytes))")
    }
}

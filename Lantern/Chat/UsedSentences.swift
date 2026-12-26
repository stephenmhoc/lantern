// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Which sentences of the passages a model was given its answer draws on: the ones an article marks.
/// The model reads far more than it uses (a short article, nearly whole), and doesn't say which part
/// it used, so this goes by the words the two share, the passages' rarer ones counting for more.
nonisolated enum UsedSentences {
    /// The most sentences marked for one answer in one article.
    private static let most = 8

    /// The sentences of `passages` that `answer` says again, in their order. Empty when none is
    /// close enough to say so.
    static func find(in passages: String, answer: String) -> [String] {
        let said = Set(words(answer))
        guard !said.isEmpty else { return [] }
        let sentences = split(passages).map { (text: $0, words: Set(words($0))) }.filter { $0.words.count >= 2 }
        var found: [String: Int] = [:]
        for sentence in sentences { for word in sentence.words { found[word, default: 0] += 1 } }
        func weight(_ words: some Sequence<String>) -> Double {
            words.reduce(0) { $0 + log(1 + Double(sentences.count) / Double(found[$1] ?? 1)) }
        }
        let scored = sentences.enumerated().compactMap { i, sentence -> (index: Int, score: Double)? in
            let shared = sentence.words.intersection(said)
            guard shared.count >= 2 else { return nil }
            let part = weight(shared) / weight(sentence.words)
            // How much of the sentence the answer has, and how much there was of it to have. With
            // two words to go by ("Do not pop blisters"), most of it.
            return part >= (shared.count == 2 ? 0.8 : 0.38) ? (i, part * Double(shared.count).squareRoot()) : nil
        }
        let best = scored.sorted { $0.score > $1.score }.prefix(most)
        guard let top = best.first?.score else { return [] }
        return best.filter { $0.score >= top * 0.5 }.map(\.index).sorted().map { sentences[$0].text }
    }

    /// The passages' sentences, headings left out. A list's item is one of its own.
    private static func split(_ passages: String) -> [String] {
        passages.components(separatedBy: "\n").flatMap { line -> [String] in
            var line = line.trimmingCharacters(in: CharacterSet(charactersIn: "…").union(.whitespaces))
            guard !line.hasPrefix("#") else { return [] }
            if line.hasPrefix("- ") { line = String(line.dropFirst(2)) }
            var sentences: [String] = []
            line.enumerateSubstrings(in: line.startIndex..., options: .bySentences) { sentence, _, _, _ in
                if let sentence { sentences.append(sentence.trimmingCharacters(in: .whitespaces)) }
            }
            return sentences
        }
    }

    /// A text's telling words, cut to their first six letters so "rewarm" and "rewarming" are one.
    private static func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { ($0.count > 2 && !common.contains($0)) || $0.contains(where: \.isNumber) }
            .map { String($0.prefix(6)) }
    }

    private static let common: Set<String> = [
        "all", "and", "any", "are", "but", "can", "did", "for", "get", "had", "has", "her", "him", "his", "how", "its",
        "may", "not", "off", "one", "our", "out", "own", "per", "she", "the", "too", "two", "use", "was", "way", "who",
        "why", "yet", "you",
        "about", "after", "also", "another", "because", "been", "before", "being", "between", "both", "could", "does",
        "each", "every", "from", "have", "having", "however", "into", "just", "less", "like", "made", "make", "many",
        "more", "most", "much", "must", "often", "only", "other", "over", "same", "should", "since", "some", "such",
        "than", "that", "their", "them", "then", "there", "these", "they", "this", "those", "through", "under", "until",
        "used", "using", "usually", "very", "were", "what", "when", "where", "which", "while", "will", "with", "within",
        "without", "would", "your",
    ]
}

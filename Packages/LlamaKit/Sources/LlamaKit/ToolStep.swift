// SPDX-License-Identifier: GPL-3.0-or-later

/// One thing a model on this device looked up while answering: its call and what came back.
enum ToolStep: Sendable {
    case web(WebSearch)
    case library(LibraryLookup)

    var name: String {
        switch self {
        case .web: WebSearch.toolName
        case .library(let l): l.tool
        }
    }

    var modelText: String {
        switch self {
        case .web(let s): s.modelText
        case .library(let l): l.deviceText
        }
    }

    private var round: Int {
        switch self {
        case .web(let s): s.round ?? 0
        case .library(let l): l.round ?? 0
        }
    }

    /// `modelText`, or for a reply from earlier in the chat, only which articles a search found.
    func text(brief: Bool) -> String {
        if brief, case .library(let l) = self { return l.briefText }
        return modelText
    }

    /// A reply's steps in the order they were made: by round, and the web's first where replies
    /// from before rounds were kept have none.
    /// Articles a Mac's model read aren't among them: they're long, no tool here reads one, and the
    /// answer holds what came of them.
    static func steps(of m: ChatMessage) -> [ToolStep] {
        let all = (m.searches ?? []).map(ToolStep.web) + (m.lookups ?? []).filter(\.isSearch).map(ToolStep.library)
        return all.enumerated().sorted { ($0.element.round, $0.offset) < ($1.element.round, $1.offset) }.map(\.element)
    }
}

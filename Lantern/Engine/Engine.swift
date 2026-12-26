// SPDX-License-Identifier: GPL-3.0-or-later

import UIKit
import Foundation
import LlamaKit
import Observation
import os
import SwiftData

/// Runs the one generation that can happen at a time: on the model picked in Settings › Models
/// (`ModelSelection`), one of this device's Gemmas or a Mac's model. One model in memory: a Gemma
/// that no longer answers is let go.
@Observable
final class Engine {
    let store = ModelStore.shared
    #if !targetEnvironment(macCatalyst)
    /// This device's library, which its Gemmas look things up in.
    let library = LibraryStore.shared
    #endif
    /// Computed: the pick is first read after `init` has moved a Mac's own pairing out of the paired slot.
    var selection: ModelSelection { .shared }
    /// The paired Mac.
    let mac: MacLink
    /// On a Mac: its own bridge and Splash (nil on iPhone and iPad).
    let thisMac: MacLink?
    /// The Mac that answers when a Mac does: this Mac's own, or the paired one.
    var answeringLink: MacLink { link(for: selection.resolved) }

    func link(for choice: ModelSelection.Choice) -> MacLink {
        choice == .thisMac ? thisMac ?? mac : mac
    }
    /// The chat that's answering. Every other chat's Send is disabled until it's done.
    private(set) var running: PersistentIdentifier?
    /// The reply being written. Read by the chat screen on a timer, not observed per token.
    private(set) var live: LiveReply?
    var isBusy: Bool { running != nil }

    @ObservationIgnored private var llama: LlamaModel?
    /// Which model `llama` is: the store's model changes when a better one finishes downloading.
    @ObservationIgnored private var loadedID: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pendingLoad: PendingLoad?
    /// A model on its way out of memory.
    @ObservationIgnored private var freeing: Task<Void, Never>?
    @ObservationIgnored private var prepared: Conversation?
    @ObservationIgnored private var prepareCount = 0
    @ObservationIgnored private var inBackground = false
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        #if DEBUG
        BridgeAPI.dumpToolsIfAsked()
        #endif
        #if targetEnvironment(macCatalyst)
        MacServer.moveOwnPairing()  // before the links read their slots
        #endif
        mac = MacLink(slot: .paired)
        thisMac = Device.isMac ? MacLink(slot: .own) : nil
        selection.attach(paired: mac, own: thisMac)
        #if !targetEnvironment(macCatalyst)
        Downloads.shared.attach([store, library])
        #endif
        // A Gemma that no longer answers is freed: one model in memory.
        selection.didChange = { [weak self] in
            guard let self else { return }
            let picked = pickedDeviceModelID
            // A load for a model that no longer answers stops, unless a reply here waits on it
            // (that reply's `finish` frees it).
            if let pendingLoad, pendingLoad.modelID != picked, !(isBusy && live?.mode.isOnDevice == true) {
                pendingLoad.cancel.set()
            }
            if picked != nil, picked == loadedID { return }
            unload()
            if let prepared { prepare(prepared) }
        }
        // The model's cache and buffers are the app's largest dirty memory, and what's in them is
        // saved: under memory pressure, give them back rather than be killed.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.unload() }
        }
    }

    // MARK: - Chats

    func send(_ text: String, attachments: [Attachment] = [], in conversation: Conversation) {
        guard !isBusy, !text.isEmpty || !attachments.isEmpty else { return }
        if conversation.messages.isEmpty { conversation.title = ChatTitler.provisional(text: text, attachments: attachments) }
        _ = frozenSystemPrompt(of: conversation)  // so the date note compares with the chat's own date
        var message = StoredMessage(isUser: true, content: text)
        message.attachments = attachments.isEmpty ? nil : attachments
        message.dateNote = conversation.dateNote()
        conversation.messages.append(message)
        generate(in: conversation)
    }

    /// Replaces the last reply with a new one. The answer it replaces (and its own earlier
    /// versions) are kept as the new one's other versions.
    func retry(in conversation: Conversation, override: ModelSelection.Choice? = nil) {
        guard !isBusy, let old = conversation.messages.last, !old.isUser else { return }
        let kept = old.allVersions.list.filter { !$0.content.isEmpty }
        conversation.messages.removeLast()
        generate(in: conversation, versions: kept, override: override)
    }

    // MARK: - Compare (see CompareView)

    /// The comparison running now, if any: its id, which reply, and the model still to answer.
    /// Set by `compare` just before B starts (`running` is set in the same turn); cleared in
    /// `finish` when B ends however it ends (answered, failed, stopped, chat deleted), after B's
    /// metrics are stamped and the chat is back on A's model. `next` is B's model while it runs.
    private(set) var comparing: (id: UUID, conversation: PersistentIdentifier, next: ModelSelection.Choice?)?
    /// The live reply that is B, and the thinking to put the chat back on if B has nothing to show.
    @ObservationIgnored private var comparison: (reply: UUID, thinking: Thinking)?

    /// Answers the last question again with `other` and keeps both answers as a pair (the current
    /// answer is A, the new one B); the current answer stays as a version, like Retry.
    ///
    /// Only B runs, through Retry's path, on `other` as a one-off: the model picked in Settings
    /// isn't changed, so the next question goes to it as always. `other` is any model that can
    /// answer now (a downloaded Gemma, a Mac's served model), or A's own with thinking flipped.
    /// If B produces nothing (failed or stopped empty) the pair is undone and the thinking is put back.
    func compare(in conversation: Conversation, with other: ModelSelection.Choice, thinking: Thinking? = nil) {
        guard !isBusy, let last = conversation.messages.indices.last else { return }
        let reply = conversation.messages[last]
        guard !reply.isUser, reply.finished, reply.error == nil, !reply.content.isEmpty else { return }
        // An answer from before replies recorded their model: taken as the chat's.
        let mode = conversation.answeringMode
        var a = reply.metrics ?? ReplyMetrics(
            modeRaw: mode.rawValue, macModel: mode == .mac ? conversation.resolvedMacModel : nil,
            modelTitle: conversation.modelTitle)
        let bThinking = thinking ?? conversation.thinking
        // The same model only with the other thinking. Told apart by name, so an answer another
        // device's model wrote can be compared with this device's.
        let sameModel = a.modelTitle == selection.title(of: other)
        let aThinks = a.thinking ?? (conversation.thinking != .off)
        guard !sameModel || aThinks != (bThinking != .off) else { return }
        // A was already one side of an earlier comparison: that pair is undone rather than left
        // with one side, so its partner is an ordinary answer again (no compareID, no vote).
        if let earlier = a.compareID {
            let (list, current) = reply.allVersions
            for v in list.indices where v != current && list[v].metrics?.compareID == earlier {
                conversation.messages[last].updateMetrics(ofVersion: v) { $0?.compareID = nil; $0?.preferred = nil }
            }
        }
        let id = UUID()
        a.compareID = id
        a.preferred = nil
        conversation.messages[last].metrics = a
        let back = conversation.thinking
        comparing = (id, conversation.persistentModelID, other)
        conversation.thinking = bThinking
        retry(in: conversation, override: other)
        guard let live, running == conversation.persistentModelID else {  // didn't start
            comparing = nil
            conversation.thinking = back
            return
        }
        comparison = (live.id, back)
    }

    /// Makes answer `index` of the last reply the one shown, with its thinking, so comparing
    /// thinking on and off can be continued either way. The model stays the one picked in Settings.
    func continueWith(in conversation: Conversation, version index: Int) {
        guard running != conversation.persistentModelID, let last = conversation.messages.indices.last,
              !conversation.messages[last].isUser,
              conversation.messages[last].allVersions.list.indices.contains(index) else { return }
        conversation.messages[last].showVersion(index)
        if let thought = conversation.messages[last].metrics?.thinking { conversation.thinking = thought ? .high : .off }
        try? conversation.modelContext?.save()
        prepare(conversation)
    }

    /// Stops the reply, including while its model is still loading.
    func stop() { task?.cancel() }

    /// `override`: a model for this reply only (B of a comparison), else the one picked.
    private func generate(
        in conversation: Conversation, trim: Bool = false, versions: [ReplyVersion] = [], override: ModelSelection.Choice? = nil
    ) {
        var reply = StoredMessage(isUser: false, finished: false)
        reply.versions = versions.isEmpty ? nil : versions
        conversation.messages.append(reply)
        conversation.lastActive = .now
        try? conversation.modelContext?.save()

        let choice = override ?? selection.resolved
        let mode = choice.mode
        let thinking = conversation.thinking
        let system = systemMessage(of: conversation, mode: mode)
        let history = [system] + conversation.history(before: conversation.messages.count - 1)
        let link = link(for: choice)
        let macModel = selection.macModel(of: choice)
        let deviceModel: CatalogModel = if case .device(let id) = choice { CatalogModel.with(id: id) ?? store.model } else { store.model }
        // Where this chat's last reply came from.
        conversation.mode = mode
        if mode == .mac, !macModel.isEmpty { conversation.macModel = macModel }
        let live = LiveReply(id: reply.id, mode: mode)
        live.modelTitle = mode == .mac ? selection.title(of: choice) : deviceModel.name
        live.macModel = macModel
        live.thinkingAsked = thinking != .off
        self.live = live
        running = conversation.persistentModelID
        UIApplication.shared.isIdleTimerDisabled = true  // a slow answer shouldn't lock the screen

        task = Task {
            await answer(
                live, in: conversation, history: history, system: system, thinking: thinking, choice: choice,
                deviceModel: deviceModel, link: link, trim: trim)
        }
    }

    /// The work of `generate`'s task, a method of its own because Xcode 26's compiler, the TestFlight
    /// release's fallback, can't compile it as one closure.
    private func answer(
        _ live: LiveReply, in conversation: Conversation, history sent: [ChatMessage], system: ChatMessage,
        thinking: Thinking, choice: ModelSelection.Choice, deviceModel: CatalogModel, link: MacLink, trim: Bool
    ) async {
        let mode = choice.mode
        var history = sent
        var stats: GenerationStats?
        var failure: Error?
        var lastSave = Date()
        do {
            let stream: AsyncThrowingStream<Generation, Error>
            if mode == .mac {
                live.phase = .waiting
                if link.route.host == nil || link.modelName.isEmpty { await link.resolve() }
                // The Mac serves one model, whichever it is now: that answers.
                let macModel = link.modelName
                live.macModel = macModel
                if macModel.isEmpty, let why = link.notServing { throw MacError.notServing(why) }
                let search = conversation.webSearch && WebSearcher.hasKey
                // Asked to drop the oldest turns (after the chat filled up): as many as the
                // model's context needs.
                if trim, let start = macFittingStart(for: conversation, system: system, limit: link.contextLength) {
                    conversation.historyStart = start
                    history = [system] + conversation.history(before: conversation.messages.count - 1)
                    live.trimmed = true
                }
                let request: MacLink.Request
                do {
                    (stream, request) = try await link.stream(
                        history, thinking: thinking, model: macModel, search: search, library: conversation.librarySearch)
                } catch MacError.contextFull where !live.trimmed && UserDefaults.standard.bool(forKey: Self.autoTrimKey) {
                    guard let start = macFittingStart(for: conversation, system: system, limit: link.contextLength)
                    else { throw MacError.contextFull(macModel) }
                    conversation.historyStart = start
                    history = [system] + conversation.history(before: conversation.messages.count - 1)
                    live.trimmed = true
                    (stream, request) = try await link.stream(
                        history, thinking: thinking, model: macModel, search: search, library: conversation.librarySearch)
                }
                if request.model != macModel { live.macModel = request.model }
                live.modelTitle = selection.title(of: choice)
                if conversation.modelContext != nil, !conversation.isDeleted { conversation.macModel = live.macModel }
                conversation.tokenLimit = link.contextLength
            } else {
                let model = deviceModel
                guard store.isDownloaded(model) else { throw EngineError.notDownloaded(model.name) }
                let llama = try await load(model)
                try Task.checkCancellation()
                // A chat with images: load the projector beside the model, if it's here.
                if history.contains(where: \.hasImages), !llama.hasVision, store.has(model.projector) {
                    try await llama.loadVision(projector: store.url(for: model.projector).path)
                    try Task.checkCancellation()
                }
                let checkpoint = self.checkpoint(for: conversation, model: model, llama: llama)
                live.phase = .waiting
                conversation.tokenLimit = llama.contextLength
                // Too long for the model: drop the oldest turns if that's wanted, else say so.
                if await llama.countTokens(history, thinking: thinking) > llama.promptLimit {
                    guard trim || UserDefaults.standard.bool(forKey: Self.autoTrimKey),
                          let start = await fittingStart(for: conversation, system: system, llama: llama)
                    else { throw LlamaError.contextFull }
                    conversation.historyStart = start
                    history = [system] + conversation.history(before: conversation.messages.count - 1)
                    live.trimmed = true
                }
                try Task.checkCancellation()
                // Closures in a `? :` here are more than Xcode 26's compiler can take.
                var search: (@Sendable (WebSearch) async -> WebSearch)?
                if system.declaresWebSearch { search = Self.searchForDevice }
                var lookUp: (@Sendable (LibraryLookup, Int) async -> LibraryLookup)?
                if system.declaresLibrary { lookUp = self.lookUp(for: history) }
                stream = llama.generate(
                    history, sampling: model.sampling, thinking: thinking, checkpoint: checkpoint,
                    search: search, lookUp: lookUp)
            }
            for try await event in stream {
                switch event {
                case .reading(let p): live.phase = .reading(p)
                case .thinking(let t): live.append(thinking: t)
                case .text(let t): live.append(text: t)
                case .searching(let q): live.phase = .searching(q)
                case .searched(let s):
                    live.add(search: s)
                    write(live, to: conversation, finished: false)  // the sources show as soon as they're in
                case .looking(let what): live.phase = .looking(what)
                case .looked(let l):
                    live.add(lookup: l)
                    write(live, to: conversation, finished: false)
                    if l.passages == true, let first = l.results.first {
                        live.phase = .looking(l.results.count == 1 ? "Reading “\(first.title)”" : "Reading \(l.results.count) articles")
                    }
                case .done(let s): stats = s
                }
                if Date().timeIntervalSince(lastSave) > 5 {  // so a crash keeps most of the answer
                    write(live, to: conversation, finished: false)
                    lastSave = .now
                }
            }
        } catch is CancellationError {
        } catch LlamaError.cancelled {
        } catch {
            failure = error
        }
        finish(live, in: conversation, stats: stats, error: failure)
    }

    private func finish(_ live: LiveReply, in conversation: Conversation, stats: GenerationStats?, error: Error?) {
        // Under the answer: the model that wrote it, then only what the answer can't do without.
        let title = live.modelTitle.isEmpty ? MacLink.displayName(live.macModel) : live.modelTitle
        var parts = [title]
        if stats == nil && error == nil { parts.insert(live.stopNote ?? "Stopped", at: 0) }
        if live.trimmed { parts.append("Earlier messages left out to fit") }
        // A reply that ran into a limit says so instead of just ending.
        let cutOff: StopReason? = switch stats?.stopReason {
        case .maxTokens?: .maxTokens
        case .contextFull?: .contextFull
        default: nil
        }
        switch cutOff {
        case .maxTokens?: parts.append("Cut off at the length limit. Ask it to continue.")
        case .contextFull?: parts.append("Cut off: this chat is full")
        default: break
        }
        // B of a comparison: stamped with A's compareID.
        let pair = comparison.flatMap { $0.reply == live.id ? $0 : nil }
        var metrics = ReplyMetrics(
            modeRaw: live.mode.rawValue, macModel: live.mode == .mac ? live.macModel : nil, modelTitle: title)
        metrics.thinking = live.thinkingAsked
        metrics.trimmed = live.trimmed ? true : nil
        metrics.cutOff = cutOff?.rawValue
        metrics.stopped = stats == nil && error == nil ? true : nil
        if pair != nil, let id = comparing?.id { metrics.compareID = id }
        // The numbers Settings › Show Reply Stats puts under the answer.
        if let stats {
            metrics.promptTokens = stats.promptTokens
            metrics.reusedTokens = live.mode == .mac ? nil : stats.reusedTokens
            metrics.generatedTokens = stats.generatedTokens
            metrics.generateSeconds = stats.generateSeconds
            metrics.tokensPerSecond = stats.generateSeconds > 0 ? stats.tokensPerSecond : nil
            metrics.totalSeconds = Date().timeIntervalSince(live.started)
        }
        write(live, to: conversation, finished: true) {
            $0.footnote = parts.joined(separator: " · ")
            $0.error = error?.localizedDescription
            $0.errorKind = error.map(Self.kind)
            $0.cutOff = cutOff
            $0.metrics = metrics
        }
        if let pair {
            // B produced nothing (failed, or stopped before any answer): A is shown again, so the
            // question keeps its answer in the history, and the pair is undone, since there's
            // nothing to compare. A B stopped with some text stays a pair.
            if live.text.isEmpty || error != nil, conversation.modelContext != nil, !conversation.isDeleted,
               let i = conversation.index(of: live.id) {
                if let c = conversation.messages[i].comparison {
                    for v in [c.a, c.b] {
                        conversation.messages[i].updateMetrics(ofVersion: v) { $0?.compareID = nil; $0?.preferred = nil }
                    }
                    conversation.messages[i].showVersion(c.a)
                    if live.text.isEmpty { conversation.messages[i].dropLastVersion() }
                }
                conversation.thinking = pair.thinking
                try? conversation.modelContext?.save()
            }
            comparison = nil
            comparing = nil
        }
        if let stats, conversation.modelContext != nil, !conversation.isDeleted {
            conversation.tokensUsed = stats.promptTokens + stats.generatedTokens
            try? conversation.modelContext?.save()
        }
        // A few words from Apple Intelligence in place of the question, once there's an answer.
        if stats != nil, error == nil, conversation.modelContext != nil, !conversation.isDeleted {
            ChatTitler.shared.titleIfNeeded(conversation)
        }
        if stats != nil, Date().timeIntervalSince(live.started) > 5 {
            UINotificationFeedbackGenerator().notificationOccurred(.success)  // you may have put it down
        }
        self.live = nil
        running = nil
        task = nil
        UIApplication.shared.isIdleTimerDisabled = false
        endBackgroundTask()
        pruneStates()
        // The pick changed while this reply ran (or B of a comparison ran on another Gemma):
        // the model in memory is the one that answers, or none.
        if llama != nil, loadedID != pickedDeviceModelID { unload() }
    }

    /// The Gemma that answers now, if one does.
    private var pickedDeviceModelID: String? {
        if case .device(let id) = selection.resolved { id } else { nil }
    }

    /// Copies the live reply into the stored message, unless the chat was deleted meanwhile.
    private func write(
        _ live: LiveReply, to conversation: Conversation, finished: Bool, extra: (inout StoredMessage) -> Void = { _ in }
    ) {
        guard conversation.modelContext != nil, !conversation.isDeleted,
              let i = conversation.index(of: live.id) else { return }
        conversation.messages[i].content = live.text
        conversation.messages[i].thinking = live.thinking
        conversation.messages[i].searches = live.searches.isEmpty ? nil : live.searches
        conversation.messages[i].lookups = live.lookups.isEmpty ? nil : live.lookups
        conversation.messages[i].finished = finished
        extra(&conversation.messages[i])
        conversation.lastActive = .now
        try? conversation.modelContext?.save()
    }

    /// The user's own instructions for new chats (Settings > Personalization), in place of the
    /// default ones; empty for the default.
    nonisolated static let customPromptKey = "customPrompt"

    /// Settings › Show Reply Stats: tokens, tokens per second, time and context under each answer.
    nonisolated static let showStatsKey = "chat.showStats"

    /// The default instructions, as the Personalization page shows them to start from.
    nonisolated static let defaultInstructions = """
        You are Lantern, a helpful assistant running privately on the user's own device. Answer \
        clearly and concisely, and use lists or numbered steps when they make an answer easier to follow.
        """

    /// The user's instructions, or nil for the default (none set, or the default as it was).
    nonisolated static var customInstructions: String? {
        let text = (UserDefaults.standard.string(forKey: customPromptKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text == defaultInstructions ? nil : text
    }

    /// The prompt new chats are created with. The date is the day the chat starts: it's stored on
    /// the chat and never changes, so the models' caches and saved states stay valid overnight.
    /// Custom instructions replace the default text; the date always follows them, since a model
    /// that searches or is asked about "today" needs it.
    nonisolated static func systemPrompt(now: Date = .now) -> String {
        let date = now.formatted(date: .complete, time: .omitted)
        if let custom = customInstructions {
            return custom + "\n\nThis conversation began on \(date)."
        }
        return """
            You are Lantern, a helpful assistant running privately on the user's own device. This \
            conversation began on \(date). Answer clearly and \
            concisely, and use lists or numbered steps when they make an answer easier to follow.
            """
    }

    /// The chat's system message for `mode`: its frozen prompt, declaring to a model on this device
    /// web search, when the chat searches and there's a key, and the library, when the chat looks
    /// there and there is one (the templates put tools in the system turn; a Mac's model is
    /// offered them with each request instead). Built the same way for `prepare`, so the cache it
    /// readies is the one the reply starts from.
    private func systemMessage(of conversation: Conversation, mode: Mode) -> ChatMessage {
        var tools: [String] = []
        if mode.isOnDevice {
            if conversation.webSearch && WebSearcher.hasKey { tools.append(WebSearch.toolName) }
            #if !targetEnvironment(macCatalyst)
            if conversation.librarySearch && library.isReady { tools.append(LibraryLookup.searchToolName) }
            #endif
        }
        return ChatMessage(role: .system, content: frozenSystemPrompt(of: conversation), tools: tools)
    }

    /// Runs a Gemma's web search. It keeps three short results: the context is 8K, not the computer's 16K.
    @Sendable private nonisolated static func searchForDevice(_ asked: WebSearch) async -> WebSearch {
        await WebSearcher.search(asked.query, topic: asked.topic, results: 3, excerpt: 700)
    }

    /// Runs a Gemma's searches of this device's library: the passages that answer the question, as
    /// many as there's room for.
    private func lookUp(for history: [ChatMessage]) -> (@Sendable (LibraryLookup, Int) async -> LibraryLookup)? {
        #if targetEnvironment(macCatalyst)
        return nil
        #else
        let local = library.local, question = LibraryLookup.question(in: history)
        return { @Sendable asked, room in
            await local.passages(asked, question: question, length: min(room, LibraryLookup.passageLength))
        }
        #endif
    }

    /// The chat's own prompt; chats from before prompts were stored get one dated when they began.
    private func frozenSystemPrompt(of conversation: Conversation) -> String {
        if conversation.systemPrompt.isEmpty { conversation.systemPrompt = Self.systemPrompt(now: conversation.created) }
        return conversation.systemPrompt
    }

    private static func kind(of error: Error) -> ReplyErrorKind {
        switch error {
        case is EngineError: .notDownloaded
        case LlamaError.contextFull: .contextFull
        case LlamaError.loadFailed, LlamaError.contextFailed: .loadFailed
        case let error as MacError: error.kind
        case is URLError: .macUnreachable
        default: .other
        }
    }

    // MARK: - A chat that no longer fits

    /// UserDefaults key (Bool, off by default). When on, a chat too long for the model drops its
    /// oldest turns by itself instead of failing with `.contextFull`.
    static let autoTrimKey = "context.autoTrim"
    /// After a reply failed with `.contextFull`: leaves the oldest turns out (they stay visible,
    /// the model just no longer sees them; the system prompt is kept) and answers again.
    func continueTrimmed(in conversation: Conversation) {
        guard !isBusy, let last = conversation.messages.last else { return }
        if !last.isUser {
            guard last.error != nil || last.content.isEmpty else { return }  // a real answer: nothing to redo
            conversation.messages.removeLast()
        }
        guard conversation.messages.last?.isUser == true else { return }
        // The answers it was to replace stay, as when it's tried again.
        generate(in: conversation, trim: true, versions: last.versions ?? [])
    }

    /// The other way out of a full chat: a new one that starts with the last exchange, so the
    /// thread isn't lost, and a question that didn't get its answer in the message box, to send.
    /// Inserted next to `conversation`; the caller selects it.
    func continueInNewChat(from conversation: Conversation) -> Conversation {
        let next = Conversation(mode: conversation.mode)
        next.thinking = conversation.thinking
        next.webSearch = conversation.webSearch
        next.librarySearch = conversation.librarySearch
        next.title = conversation.title
        // The last question and its answer, if they're short enough to be worth carrying over.
        var usable = conversation.messages.filter { $0.error == nil && !$0.content.isEmpty && $0.finished }
        if let last = usable.last, last.isUser {
            next.draft = last.content
            usable.removeLast()
        }
        var tail = Array(usable.suffix(2))
        if tail.first?.isUser == false { tail.removeFirst() }
        if tail.count == 2, tail.reduce(0, { $0 + $1.content.utf8.count }) < 8000 {
            next.messages = tail.map { StoredMessage(isUser: $0.isUser, content: $0.content, footnote: $0.footnote) }
        }
        conversation.modelContext?.insert(next)
        try? conversation.modelContext?.save()
        return next
    }

    /// The first message to keep so the chat fits with room to grow: the oldest turns go first, a
    /// turn at a time, down to at most the latest question. Nil if even that is too long.
    private func fittingStart(for conversation: Conversation, system: ChatMessage, llama: LlamaModel) async -> Int? {
        let end = conversation.messages.count - 1  // the reply being written
        let starts = conversation.messages[..<end].indices.filter { $0 > conversation.historyStart && conversation.messages[$0].isUser }
        let thinking = conversation.thinking
        let budget = llama.promptLimit * 2 / 3
        for (n, start) in starts.enumerated() {
            let kept = conversation.messages[start..<end].compactMap { $0.chatMessage }
            let tokens = await llama.countTokens([system] + kept, thinking: thinking)
            if tokens <= budget || (n == starts.count - 1 && tokens <= llama.promptLimit) { return start }
        }
        return nil
    }

    /// `fittingStart` for a Mac's model, whose tokens can't be counted here: the first question
    /// from which the chat, at about 3 characters a token (fewer than English has, so it errs
    /// short), takes at most two thirds of the model's context. Nil if nothing can be left out.
    private func macFittingStart(for conversation: Conversation, system: ChatMessage, limit: Int) -> Int? {
        let end = conversation.messages.count - 1  // the reply being written
        let starts = conversation.messages[..<end].indices.filter { $0 > conversation.historyStart && conversation.messages[$0].isUser }
        guard !starts.isEmpty else { return nil }
        func tokens(_ m: ChatMessage) -> Int {
            let text = m.content.count + (m.searches ?? []).reduce(0) { $0 + $1.modelText.count }
                + (m.lookups ?? []).reduce(0) { $0 + $1.modelText.count }
            return text / 3 + (m.images?.count ?? 0) * 1_024
        }
        let budget = limit * 2 / 3
        return starts.first { start in
            tokens(system) + conversation.messages[start..<end].compactMap(\.chatMessage).reduce(0) { $0 + tokens($1) } <= budget
        } ?? starts.last
    }

    /// The most a chat can hold with the model that answers, in tokens.
    var contextLimit: Int {
        selection.mode.isOnDevice ? Int(llama?.contextLength ?? Int(store.model.options.contextLength)) : answeringLink.contextLength
    }

    /// Whether attached images are seen by the model that answers: on this device once its
    /// projector is here, on a Mac if its model has vision (checked when sending).
    var canSeeImages: Bool { selection.mode.isOnDevice ? store.hasProjector : true }

    // MARK: - Getting ready ahead of a message

    /// Loads the chat's model and gets its cache ready (its saved state, or for a new chat the
    /// system prompt), so the first reply doesn't wait for either. Call when a chat opens or
    /// typing starts; cheap to call again. Does nothing while a reply is being written.
    func prepare(_ conversation: Conversation) {
        guard !isBusy, !inBackground, conversation.modelContext != nil, !conversation.isDeleted else { return }
        prepared = conversation
        let mode = selection.mode
        if mode == .mac {
            answeringLink.prepare()  // finds the Mac while the question is typed
            return
        }
        guard store.isReady else { return }
        let model = store.model
        let history = [systemMessage(of: conversation, mode: mode)]
            + conversation.history(before: conversation.messages.count)
        let thinking = conversation.thinking
        prepareCount += 1
        let turn = prepareCount
        Task {
            guard let llama = try? await load(model), turn == prepareCount, !isBusy, !inBackground,
                  conversation.modelContext != nil, !conversation.isDeleted else { return }
            let checkpoint = self.checkpoint(for: conversation, model: model, llama: llama)
            await llama.prepare(history, thinking: thinking, checkpoint: checkpoint)
        }
    }

    // MARK: - Saved state

    private static let stateRoot = Folders.caches.appending(path: "kv")
    /// Above this, the least recently used chats' states are deleted. A long Gemma chat's state is
    /// a few tens of MB.
    private static let stateBudget: Int64 = 3_000_000_000

    /// Where a chat's model state is saved: Caches/kv/<id>. iOS may empty Caches when storage
    /// runs low, which only costs reading the chat again.
    static func stateDirectory(for conversation: Conversation) -> URL {
        if conversation.stateID.isEmpty { conversation.stateID = UUID().uuidString }
        return stateRoot.appending(path: conversation.stateID)
    }

    /// Where one model's state for a chat is saved: Caches/kv/<id>/<model id>. Each model keeps
    /// its own (a chat continued on another device, with another model, starts its own there).
    /// States saved before this sat in the chat's directory itself: `checkpoint` has the
    /// loaded model adopt its own from there (`LlamaModel.adoptLegacyState`, on its queue).
    static func stateDirectory(for conversation: Conversation, model: CatalogModel) -> URL {
        stateDirectory(for: conversation).appending(path: model.id)
    }

    /// The model's state directory for this chat, after queueing the move of any state it saved
    /// in the chat's directory before each model had its own. No file I/O here.
    private func checkpoint(for conversation: Conversation, model: CatalogModel, llama: LlamaModel) -> URL {
        let directory = Self.stateDirectory(for: conversation, model: model)
        llama.adoptLegacyState(from: directory.deletingLastPathComponent(), into: directory)
        return directory
    }

    /// Saves the loaded model's state for the chat it holds, if the last clean turn end isn't on
    /// disk yet. It normally is (it's written right after each reply), so this is a cheap way to be
    /// sure when leaving a chat. Unloading and leaving the app do it themselves.
    func saveState() {
        guard let llama else { return }
        Task { await llama.flush() }
    }

    /// Deletes a chat's saved model state. Call when the chat is deleted (before or after).
    func forgetState(for conversation: Conversation) {
        guard !conversation.stateID.isEmpty else { return }
        let directory = Self.stateRoot.appending(path: conversation.stateID)
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: directory) }
    }

    /// Deletes the states of chats that are gone: deleted on another device.
    func forgetStates(except chats: [Conversation]) {
        let kept = Set(chats.map(\.stateID)), root = Self.stateRoot
        Task.detached(priority: .utility) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            where UUID(uuidString: name) != nil && !kept.contains(name) {
                try? FileManager.default.removeItem(at: root.appending(path: name))
            }
        }
    }

    private func pruneStates() {
        let root = Self.stateRoot, budget = Self.stateBudget
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
            let chats = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []).map { directory in
                // Each model's state is in a folder of its own (and older ones beside them).
                let files = (fm.enumerator(at: directory, includingPropertiesForKeys: Array(keys))?.allObjects as? [URL]) ?? []
                let values = files.compactMap { try? $0.resourceValues(forKeys: keys) }
                return (directory, values.reduce(Int64(0)) { $0 + Int64($1.fileSize ?? 0) },
                        values.compactMap(\.contentModificationDate).max() ?? .distantPast)
            }
            var total = chats.reduce(Int64(0)) { $0 + $1.1 }
            for chat in chats.sorted(by: { $0.2 < $1.2 }) where total > budget {
                try? fm.removeItem(at: chat.0)
                total -= chat.1
            }
        }
    }

    // MARK: - Leaving the app

    /// iOS doesn't allow GPU work in the background, so an on-device reply stops when you leave,
    /// and a reply from the Mac gets the few seconds iOS allows to finish. The on-device model is
    /// then unloaded: its state is saved, and a suspended app holding gigabytes is the first to
    /// be killed.
    func didEnterBackground() {
        inBackground = true
        if let live {
            if live.mode.isOnDevice {
                live.stopNote = "Stopped when you left Lantern"
                stop()
            } else {
                endBackgroundTask()  // one from leaving before, during the same reply
                backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
                    self?.live?.stopNote = "Stopped when you left Lantern"
                    self?.stop()
                    self?.endBackgroundTask()  // now, or iOS ends the app
                }
            }
        }
        guard llama != nil || pendingLoad != nil else { return }
        let stopping = live?.mode.isOnDevice == true ? task : nil
        var release = UIBackgroundTaskIdentifier.invalid
        release = UIApplication.shared.beginBackgroundTask(withName: "Save chat state") {
            UIApplication.shared.endBackgroundTask(release)
            release = .invalid
        }
        Task {
            await stopping?.value
            if inBackground {  // not back in front already
                if let pendingLoad {
                    pendingLoad.cancel.set()
                    _ = try? await pendingLoad.task.value
                }
                if inBackground, let old = llama { await free(old).value }
                #if !targetEnvironment(macCatalyst)
                library.local.close()  // its indexes and caches; opened again when it's asked
                #endif
            }
            if release != .invalid { UIApplication.shared.endBackgroundTask(release) }
        }
    }


    /// Back in front: load the model for the chat that was open again.
    func didBecomeActive() {
        inBackground = false
        endBackgroundTask()
        // Connections, and Lantern's own tailnet node's paths, may not have survived suspension:
        // check the route again while the user reads and types.
        if selection.mode == .mac { answeringLink.cameToFront() }
        if let prepared, llama == nil { prepare(prepared) }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }


    // MARK: - Models

    /// Quitting (the Mac): stops any reply, saves the model's state and frees it. llama.cpp's
    /// Metal device is torn down as the process exits and aborts if a model still holds its buffers.
    func shutDown() async {
        let running = task
        task?.cancel()
        await running?.value
        pendingLoad?.cancel.set()
        _ = try? await pendingLoad?.task.value
        pendingLoad = nil
        if let old = llama {
            llama = nil
            await old.flush()  // `old` is freed here, its last reference gone
        }
    }

    /// Frees the model's memory, after saving the state of the chat it holds. It's loaded again
    /// when next needed. Called on a memory warning.
    func unload() {
        guard !isBusy, let old = llama else { return }
        free(old)
    }

    /// Lets go of the loaded model once its state is saved. The next load waits for it: two models
    /// at once are more than a phone has room for.
    @discardableResult
    private func free(_ old: LlamaModel) -> Task<Void, Never> {
        llama = nil
        loadedID = nil
        let before = freeing
        let task = Task {
            await before?.value
            await old.flush()
        }
        freeing = task
        return task
    }

    /// Removes one of this device's models: stops any reply on it, frees it, deletes its files.
    func removeModel(_ model: CatalogModel) async {
        if loadedID == model.id || pendingLoad?.modelID == model.id {
            if live?.mode.isOnDevice == true {
                let running = task
                stop()
                await running?.value
            }
            if let pending = pendingLoad, pending.modelID == model.id {
                pending.cancel.set()
                _ = try? await pending.task.value
            }
            if let old = llama, loadedID == model.id { await free(old).value }
        }
        store.remove(model)
    }

    /// One load at a time, shared by whoever asks (a `prepare` and the message sent while it was
    /// still loading). Cancelling the caller's task (Stop) abandons the load. Another model
    /// loaded already is freed first: one in memory.
    private func load(_ model: CatalogModel) async throws -> LlamaModel {
        try Task.checkCancellation()
        if let llama, loadedID == model.id { return llama }
        if let old = llama { free(old) }  // another Gemma: free it first
        if let freeing {
            await freeing.value
            if self.freeing == freeing { self.freeing = nil }
            return try await load(model)
        }
        // Another model's load, or one that was given up on: out of the way first.
        if let current = pendingLoad, current.modelID != model.id || current.cancel.isSet {
            current.cancel.set()
            _ = try? await current.task.value
            if pendingLoad === current { pendingLoad = nil }
            return try await load(model)
        }
        let pending: PendingLoad
        if let current = pendingLoad {
            pending = current
        } else {
            var options = model.options
            // Gemma drafts with its MTP model once that's downloaded; until then it runs without.
            if store.has(model.drafter) { options.draftModel = store.url(for: model.drafter).path }
            let path = store.url(for: model.weights).path
            let cancel = CancelFlag()
            let report: @Sendable (Float) -> Void = { progress in
                Task { @MainActor in
                    if let live = self.live, case .loading = live.phase { live.phase = .loading(Double(progress)) }
                }
            }
            pending = PendingLoad(modelID: model.id, cancel: cancel, task: Task.detached(priority: .userInitiated) {
                try LlamaModel(path: path, options: options, progress: report, isCancelled: { cancel.isSet })
            })
            pendingLoad = pending
        }
        if let live, live.mode.isOnDevice { live.phase = .loading(0) }
        do {
            let loaded = try await withTaskCancellationHandler {
                try await pending.task.value
            } onCancel: {
                pending.cancel.set()
            }
            if pendingLoad === pending {
                pendingLoad = nil
                // Given up on as it finished (the app left, another model was picked): not kept.
                if pending.cancel.isSet { throw CancellationError() }
                llama = loaded
                loadedID = model.id
            }
            guard let llama else { throw CancellationError() }
            return llama
        } catch {
            if pendingLoad === pending { pendingLoad = nil }
            throw error
        }
    }
}

/// A model on its way into memory.
private final class PendingLoad {
    let modelID: String
    let cancel: CancelFlag
    let task: Task<LlamaModel, Error>

    init(modelID: String, cancel: CancelFlag, task: Task<LlamaModel, Error>) {
        self.modelID = modelID
        self.cancel = cancel
        self.task = task
    }
}

nonisolated final class CancelFlag: Sendable {
    private let flag = OSAllocatedUnfairLock(initialState: false)
    var isSet: Bool { flag.withLock { $0 } }
    func set() { flag.withLock { $0 = true } }
}

/// The reply being written. Plain (not observed): the chat screen polls `revision` a few times a
/// second, so tokens arriving at 150 a second don't each cause a UI update.
final class LiveReply {
    enum Phase: Equatable {
        case loading(Double), waiting, reading(Double), thinking, answering
        /// Waiting for a web search the model asked for.
        case searching(String)
        /// Waiting for a library lookup the model asked for, or reading what it found: the words to show
        /// ("Searching your library for “frostbite”", "Reading “Frostbite”"), from `Generation.looking`.
        case looking(String)

        /// The same for every progress value of a phase.
        fileprivate var step: Int {
            switch self {
            case .loading: 0
            case .waiting: 1
            case .reading: 2
            case .thinking: 3
            case .answering: 4
            case .searching: 5
            case .looking: 6
            }
        }
    }

    let id: UUID
    let mode: Mode
    /// For `.mac`: the model answering, by id.
    var macModel = ""
    let started = Date()
    var phase: Phase = .waiting {
        didSet {
            revision += 1
            if phase.step != oldValue.step { phaseStarted = Date() }
        }
    }
    private(set) var thinking = ""
    private(set) var text = ""
    /// Web searches run so far, in order.
    private(set) var searches: [WebSearch] = []
    /// Library lookups made so far, in order.
    private(set) var lookups: [LibraryLookup] = []
    private(set) var revision = 0
    /// Why it stopped, if it was stopped for the user rather than by them.
    var stopNote: String?
    /// When the current phase began (loading, reading, thinking…), for "Thinking · 12 s".
    private(set) var phaseStarted = Date()
    /// On device: the model answering, as it was when the reply began.
    var modelTitle = ""
    /// Asked to think, or a Mac model that always does.
    var thinkingAsked = false
    /// The oldest turns were left out of what the model saw, to fit its context.
    var trimmed = false

    init(id: UUID, mode: Mode) {
        self.id = id
        self.mode = mode
    }

    func append(thinking t: String) {
        thinking += t
        phase = .thinking
    }

    func append(text t: String) {
        text += t
        phase = .answering
    }

    func add(search: WebSearch) {
        searches.append(search)
        revision += 1
    }

    func add(lookup: LibraryLookup) {
        lookups.append(lookup)
        revision += 1
    }
}

nonisolated enum EngineError: LocalizedError {
    case notDownloaded(String)
    var errorDescription: String? {
        switch self {
        case .notDownloaded(let name): "\(name) hasn't been downloaded yet. Download it in Settings › Models."
        }
    }
}

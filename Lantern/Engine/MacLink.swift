// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import LlamaKit
import Network
import Observation
import os

/// A Mac's models, through its bridge (Splash behind it, serving one model at a time). The home
/// network comes first (it works without the internet); the tailnet is the way in from elsewhere,
/// through Lantern's own tailnet node (on a Mac, the bridge's) or the Tailscale app's VPN,
/// whichever answers first.
///
/// One per pairing slot (`MacPairing.Slot`): `.paired`, the Mac this device uses, and on a Mac
/// `.own`, its own bridge on 127.0.0.1 (no tailnet there). The statics (`lanHost`,
/// `isConfigured`, `computerName`) mean the paired Mac.
@Observable
final class MacLink {
    enum Route: Hashable {
        case unknown, checking, unreachable
        case lan(String)
        /// `viaApp`: through the Tailscale app's VPN rather than Lantern's own node.
        case tailnet(String, viaApp: Bool)

        var label: String {
            switch self {
            case .unknown: "Not checked"
            case .checking: "Checking…"
            case .lan: "Home network"
            case .tailnet(_, let app): app ? "Tailnet (Tailscale app)" : "Tailnet"
            case .unreachable: "Not reachable"
            }
        }

        var host: String? {
            switch self {
            case .lan(let h), .tailnet(let h, _): h
            default: nil
            }
        }

        var isTailnet: Bool { if case .tailnet = self { true } else { false } }
    }

    /// Where the time before a Mac reply's first token went, for the reply's footnote.
    struct Timings {
        /// Finding the Mac (only when the route had to be checked first).
        var findSeconds: Double = 0
        /// Opening the connection (DNS, TCP, the tailnet's handshake), from URLSession's metrics.
        var connectSeconds: Double?
        /// Loading and reading the prompt (unused: the OpenAI API doesn't say).
        var loadSeconds: Double = 0
        var readSeconds: Double = 0
        /// Everything the server did for the request, without the network. Nil until the final chunk.
        var serverSeconds: Double?
    }

    /// One request to the Mac, handed back with its stream so a reply reads its own route and
    /// timings, never another request's. `timings` is complete once the stream has yielded `.done`.
    final class Request {
        /// The route it went out on.
        let route: Route
        /// The model that answered: the one asked for, or the Mac's own if it had switched.
        let model: String
        fileprivate(set) var timings: Timings

        fileprivate init(route: Route, model: String, timings: Timings) {
            self.route = route
            self.model = model
            self.timings = timings
        }
    }

    /// "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M" → "Inkling 2 Mini", "gemma4:31b-mlx" → "Gemma 4 31B".
    nonisolated static func displayName(_ model: String) -> String {
        guard !model.isEmpty else { return "Mac" }
        let parts = model.split(separator: ":", maxSplits: 1).map(String.init)
        var name = parts[0].split(separator: "/").last.map(String.init) ?? parts[0]
        // A repository's format ("Inkling-2-Mini-GGUF") isn't part of the model's name.
        name = name.replacing(/(?i)[-_](gguf|mlx)$/, with: "")
        // "gemma4" → "gemma 4": a number stuck to the family name.
        name = name.replacing(/([a-z])([0-9])/) { "\($0.output.1) \($0.output.2)" }
        var words = name.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " }).map { word in
            word.count <= 3 && word.contains(where: \.isNumber) ? word.uppercased() : word.prefix(1).uppercased() + word.dropFirst()
        }
        // A size tag ("31b", not "latest", "mlx" or a quant) says which of a family it is.
        if parts.count > 1 {
            let size = parts[1].split(separator: "-").first.map(String.init) ?? ""
            if size.range(of: #"^[0-9.]+[bm]$"#, options: .regularExpression) != nil,
               !["inkling", "muse"].contains(where: { name.lowercased().hasPrefix($0) }) {
                words.append(size.uppercased())
            }
        }
        return words.joined(separator: " ")
    }

    // The paired Mac's settings, edited with @AppStorage in ComputersView (Settings › Connections).
    /// `modelKey`: the model the Mac served when last checked.
    nonisolated static let lanKey = "mac.lan", tailnetKey = "mac.tailnet", modelKey = "mac.model"
    /// The models the Mac listed last time, so the picker has them before the Mac is checked.
    private static let knownModelsKey = "mac.knownModels"

    /// A slot's settings: its addresses (no tailnet for `.own`), the model it serves, the models it
    /// listed, its name.
    struct Keys {
        let lan: String, tailnet: String?, model: String, knownModels: String, name: String

        static func of(_ slot: MacPairing.Slot) -> Keys {
            slot == .paired
                ? Keys(lan: lanKey, tailnet: tailnetKey, model: modelKey, knownModels: knownModelsKey, name: computerNameKey)
                : Keys(lan: "mac.own.lan", tailnet: nil, model: "mac.own.model", knownModels: "mac.own.knownModels", name: "mac.own.name")
        }
    }
    // The Mac Studio by its Bonjour and MagicDNS names, so a fresh install finds it with no setup.
    static let defaultLAN = "", defaultTailnet = ""  // set by pairing; no Mac is assumed
    /// A chat's limit when the Mac hasn't said its model's.
    static let defaultContext = 16384

    let slot: MacPairing.Slot
    let keys: Keys
    var tailnet: Tailnet { Tailnet.shared }
    private(set) var route: Route = .unknown
    /// The models the Mac serves (one: Splash's), from the last check (or the one before, until
    /// the Mac answers).
    private(set) var models: [String]
    /// Why the Mac answered but can't serve yet (a model loading, nothing picked, Splash failed),
    /// from the last check. Nil once it serves a model.
    private(set) var notServing: String?
    /// The bridge's catalog, from the last check. Nil until it answers, and from a bridge before
    /// 0.3.0, which serves its one model and can't switch.
    private(set) var catalog: BridgeAPI.Catalog?
    /// The model the Mac serves (its id), kept from the last check.
    private(set) var modelName: String

    private var defaults: UserDefaults { .standard }
    /// The chat's limit: the model's context, as the Mac listed it.
    var contextLength: Int { contextLengths[modelName] ?? Self.defaultContext }
    @ObservationIgnored private var contextLengths: [String: Int] = [:]
    /// Models that refused `reasoning_effort`; they're asked without it from then on.
    @ObservationIgnored private var cannotThink: Set<String> = []
    /// Set when the device's network changes (left home, Wi-Fi to cellular): the route found
    /// before may lead nowhere, and sending on it would wait for a connection that never comes.
    @ObservationIgnored private var routeIsStale = false
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var lastPath: (status: NWPath.Status, interfaces: [NWInterface.InterfaceType])?
    @ObservationIgnored private var resolving: Task<Route, Never>?
    /// What the bridge says each model can do ("vision", "thinking", "tools").
    @ObservationIgnored fileprivate var capabilityCache: [String: Set<String>] = [:]
    /// Bumped when the computer's addresses change, so a check begun before doesn't land after.
    /// Observed: `isConfigured` reads it, since the pairing (Keychain) and addresses (defaults) it
    /// depends on aren't, and a view that read it before pairing must update after.
    fileprivate var configuration = 0

    init(slot: MacPairing.Slot = .paired) {
        self.slot = slot
        keys = Keys.of(slot)
        models = UserDefaults.standard.stringArray(forKey: keys.knownModels) ?? []
        modelName = UserDefaults.standard.string(forKey: keys.model) ?? ""
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let summary = (path.status, path.availableInterfaces.map(\.type))
            Task { @MainActor in self?.networkChanged(summary) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "Lantern.MacLink.path"))
    }

    private func networkChanged(_ path: (status: NWPath.Status, interfaces: [NWInterface.InterfaceType])) {
        defer { lastPath = path }
        guard let last = lastPath, last.status != path.status || last.interfaces != path.interfaces else { return }
        routeIsStale = true
        // If the Mac was in use, find it again on the new network now, not when the next
        // question is sent.
        if route.host != nil { Task { await resolve() } }
    }

    /// Back from the background: the route is checked again before it's used.
    func cameToFront() {
        routeIsStale = true
    }

    @ObservationIgnored private var recheck: Task<Void, Never>?

    /// While Splash starts (or after it failed), asks again every few seconds, so the chat's
    /// banner goes once the model is served.
    private func recheckSoon() {
        guard recheck == nil else { return }
        recheck = Task {
            try? await Task.sleep(for: .seconds(4))
            recheck = nil
            let downloading = catalog?.models.contains(where: { $0.state == "downloading" }) == true
            guard notServing != nil || downloading, !Task.isCancelled else { return }
            routeIsStale = true
            await resolve()
        }
    }

    /// Finds the Mac ahead of a question (a chat opened, typing started) if it isn't known or the
    /// network changed, so sending doesn't wait for it. Splash keeps its model loaded: nothing to warm.
    func prepare() {
        guard route.host == nil || routeIsStale, resolving == nil, isConfigured else { return }
        Task { await resolve() }
    }

    /// Checks both routes at once and uses the home network if it answers (it works without the
    /// internet). The tailnet doesn't wait out the home network's timeout when away from home:
    /// once it has answered, the home network gets only a moment longer.
    @discardableResult
    func resolve() async -> Route {
        if let resolving { return await resolving.value }
        let task = Task { await performResolve() }
        resolving = task
        defer { resolving = nil }
        return await task.value
    }

    private func performResolve() async -> Route {
        if route.host == nil { route = .checking }
        routeIsStale = false
        let generation = configuration
        let lan = Self.normalized(lanHost)
        let tail = Self.normalized(tailnetHost)
        let tailnet = tailnet
        let slot = slot
        var tailViaApp = false
        typealias Listing = Served
        enum Probe { case lan(Listing?), tail(Listing?, viaApp: Bool), graceOver }
        let (l, t): (Listing?, Listing?) = await withTaskGroup(of: Probe.self) { group in
            group.addTask { .lan(await Self.listing(lan, slot: slot)) }
            group.addTask {
                // Lantern's own tailnet node starts at launch: give it a moment rather than probing
                // without it. Only this probe waits, so the home network (which works with the
                // internet down, when the node never connects) answers at once.
                guard tail != nil else { return .tail(nil, viaApp: false) }
                await tailnet.waitWhileStarting(upTo: .seconds(8))
                // A cold node's first connection through a relay can take seconds. With both
                // Lantern's node and the Tailscale app's VPN up, the first to answer wins: the VPN
                // stays connected while Lantern is in the background, the node starts over.
                guard let node = await tailnet.session else {
                    return .tail(await Self.listing(tail, timeout: 6), viaApp: true)
                }
                return await withTaskGroup(of: (Listing?, Bool).self) { race in
                    race.addTask { (await Self.listing(tail, session: node, timeout: 6), false) }
                    race.addTask { (await Self.listing(tail, timeout: 6), true) }
                    var last: (Listing?, Bool) = (nil, false)
                    for await result in race {
                        last = result
                        if result.0 != nil { race.cancelAll(); break }
                    }
                    return .tail(last.0, viaApp: last.1)
                }
            }
            // Outer nil: not back yet. Inner nil: no answer.
            var l: Listing??, t: Listing??
            var viaApp = false
            var graceStarted = false
            while let probe = await group.next() {
                switch probe {
                case .lan(let r): l = .some(r)
                case .tail(let r, let app): t = .some(r); viaApp = app
                case .graceOver: if l == nil { l = .some(nil) }
                }
                if case .some(.some) = l { break }  // home answered: use it
                if l != nil, t != nil { break }
                // Away from home the local name never answers: don't sit out its timeout. At home
                // it gets a second: a `.local` name and TLS take ~0.4 s, longer than the tailnet's
                // MagicDNS name, and the home network is the route that works with the internet down.
                if case .some(.some) = t, l == nil, !graceStarted {
                    graceStarted = true
                    group.addTask {
                        try? await Task.sleep(for: .seconds(1))
                        return .graceOver
                    }
                }
            }
            group.cancelAll()
            tailViaApp = viaApp
            return (l ?? nil, t ?? nil)
        }
        // The addresses changed while this check was out: the check that follows has the say.
        guard generation == configuration else { return route }
        if let lan, let l {
            route = .lan(lan)
            apply(l)
        } else if let tail, let t {
            route = .tailnet(tail, viaApp: tailViaApp)
            apply(t)
        } else {
            route = .unreachable
            apply(Served(models: [], notServing: nil))
        }
        return route
    }

    /// Takes in what the Mac said: its catalog (or, from an older bridge, its one model), the
    /// model it serves, and why it serves none.
    func apply(_ listing: Served) {
        if listing.catalog != catalog { catalog = listing.catalog }
        if notServing != listing.notServing { notServing = listing.notServing }
        if notServing != nil || catalog?.models.contains(where: { $0.state == "downloading" }) == true { recheckSoon() }
        let served = listing.models.map(\.name)
        if models != served { models = served }
        if !listing.models.isEmpty {
            for m in listing.models {
                capabilityCache[m.name] = m.capabilities
                contextLengths[m.name] = m.contextLength
            }
        }
        if !models.isEmpty { defaults.set(models, forKey: keys.knownModels) }
        // The Mac serves one model (Splash's): it's the one that answers.
        let current = catalog.map { $0.current ?? "" } ?? models.first
        if let current, current != modelName, route.host != nil {
            modelName = current
            defaults.set(current, forKey: keys.model)
        }
        // The Mac signed in to its tailnet since pairing: its address there is the way in from away.
        if let address = catalog?.tailnetAddress, !address.isEmpty, let key = keys.tailnet,
           defaults.string(forKey: key) != address {
            defaults.set(address, forKey: key)
            routeIsStale = true
        }
        ModelSelection.shared.linkChanged()
    }

    static func normalized(_ host: String) -> String? {
        var h = host.trimmingCharacters(in: .whitespaces)
        if h.isEmpty { return nil }
        if let r = h.range(of: "://") { h = String(h[r.upperBound...]) }
        // The bridge's port.
        if !h.contains(":") { h += ":\(MacPairing.bridgePort)" }
        return h
    }

    /// The Mac's catalog (`/lantern/v1/models`): the model it serves and what it can do, or why it
    /// serves none. A bridge before 0.3.0 has no catalog (404): its `/v1/models` instead, with
    /// the reason while Splash starts or after it failed (503). Nil if the host doesn't answer.
    static func listing(
        _ host: String?, session: URLSession? = nil, timeout: TimeInterval = 2.5, slot: MacPairing.Slot = .paired
    ) async -> Served? {
        let session = session ?? MacPairing.session(slot)
        guard let host, var request = MacPairing.request(host, "/lantern/v1/models", timeout: timeout, slot: slot) else { return nil }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let answer: (Data, URLResponse)
        do { answer = try await session.data(for: request) } catch {
            noteRefusal(error, slot: slot)
            return nil
        }
        let code = (answer.1 as? HTTPURLResponse)?.statusCode
        if code == 401 { refusal.withLock { $0[slot] = .notPaired } }
        if code == 200, let catalog = try? BridgeAPI.decoder.decode(BridgeAPI.Catalog.self, from: answer.0) {
            refusal.withLock { $0[slot] = nil }
            return served(catalog)
        }
        guard code == 404 else { return nil }
        return await oldListing(host, session: session, timeout: timeout, slot: slot)
    }

    private static func noteRefusal(_ error: Error, slot: MacPairing.Slot) {
        if MacPairing.isUntrusted(error, slot: slot) { refusal.withLock { $0[slot] = .untrusted } }
        // Not paired: the bridge's own certificate can't be trusted yet, so nothing was sent.
        else if !MacPairing.isPaired(slot), MacPairing.isCertificateError(error) { refusal.withLock { $0[slot] = .notPaired } }
    }

    /// What a catalog says the Mac serves, and why it serves nothing.
    static func served(_ catalog: BridgeAPI.Catalog) -> Served {
        let serving = catalog.models.filter { $0.state == "serving" }
        var why: String?
        if serving.isEmpty {
            let name = catalog.name ?? "The Mac"
            if let current = catalog.currentModel {
                switch current.state {
                case "loading": why = "\(current.name) is starting."
                case "failed": why = current.message ?? "\(current.name) couldn't start."
                case "downloading", "not_installed": why = "\(current.name) isn't downloaded on \(name) yet."
                case "unsupported": why = current.message ?? "\(current.name) needs a newer Splash."
                default: why = "\(current.name) is starting."
                }
            } else {
                switch catalog.splash?.state {
                case "missing": why = "Splash isn't installed on \(name)."
                case "outdated": why = "Splash on \(name) needs an update."
                case "installing": why = "\(name) is installing Splash."
                case "failed": why = catalog.splash?.message ?? "Splash failed on \(name)."
                default: why = "\(name) isn't running a model."
                }
            }
        }
        return Served(
            models: serving.map { ServedModel(name: $0.id, contextLength: $0.contextLength, capabilities: $0.capabilities) },
            notServing: why, catalog: catalog)
    }

    /// A bridge before 0.3.0: the OpenAI list of its one model.
    private static func oldListing(_ host: String, session: URLSession, timeout: TimeInterval, slot: MacPairing.Slot) async -> Served? {
        guard var request = MacPairing.request(host, "/v1/models", timeout: timeout, slot: slot) else { return nil }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let answer: (Data, URLResponse)
        do { answer = try await session.data(for: request) } catch {
            noteRefusal(error, slot: slot)
            return nil
        }
        let code = (answer.1 as? HTTPURLResponse)?.statusCode
        if code == 401 { refusal.withLock { $0[slot] = .notPaired } }
        if code == 503 {
            refusal.withLock { $0[slot] = nil }
            let message = (try? JSONDecoder().decode(BridgeAPI.ErrorBody.self, from: answer.0))?.message
            return Served(models: [], notServing: message ?? "")
        }
        guard code == 200, let list = try? JSONDecoder().decode(BridgeAPI.ModelList.self, from: answer.0) else { return nil }
        refusal.withLock { $0[slot] = nil }
        return Served(models: list.data.map {
            ServedModel(name: $0.id, contextLength: $0.lantern?.context_length, capabilities: $0.capabilities)
        }, notServing: nil)
    }

    /// Why each computer last turned Lantern away (no pairing, or not the paired certificate), so a
    /// reply that can't reach it says that rather than "can't reach". Cleared when it answers.
    nonisolated static let refusal = OSAllocatedUnfairLock<[MacPairing.Slot: MacError]>(initialState: [:])

    /// Stops when the reading task is cancelled. A route that has gone stale (left home, Wi-Fi
    /// dropped) gets one fresh check and retry before giving up. The `Request` returned with the
    /// stream has the route and, once `.done` arrives, the timings.
    ///
    /// With `search`, a model the bridge lists with `tools` is offered `web_search`. When it calls it,
    /// this device runs the search (`WebSearcher`), the call and its results go back as a tool turn and
    /// the model carries on: up to `searchRounds` times, after which it's asked to answer (the
    /// tools still declared, so the prompt stays what the chat is sent with next, but `tool_choice`
    /// none). Calls are numbered and shaped as `BridgeAPI.messages` renders the reply back later. Each search is reported as `.searching` and `.searched`, for the reply to keep.
    ///
    /// With `library`, and this Mac's library ready (`hasLibrary`), such a model is also offered
    /// `search_library` and `read_article`, run through this link (`/lantern/v1/library/…`): at most
    /// `LibraryLookup.lookupLimit` lookups a reply, over `libraryRounds` rounds. Each is reported as
    /// `.looking` and `.looked`.
    ///
    /// A chat too long for the model fails with `MacError.contextFull`; a reply that fills the
    /// context ends with `stopReason` `.contextFull`.
    func stream(
        _ messages: [ChatMessage], thinking: Thinking, model: String, search: Bool = false, library: Bool = false
    ) async throws -> (stream: AsyncThrowingStream<Generation, Error>, request: Request) {
        var timings = Timings()
        let started = ContinuousClock.now
        if route.host == nil || routeIsStale { await resolve() }
        timings.findSeconds = (ContinuousClock.now - started).seconds
        var messages = messages
        // Images go in each message's `images`, for a model that can see. One that can't is sent
        // the text alone, unless the question itself is about an image.
        if model.isEmpty, let notServing { throw MacError.notServing(notServing) }
        if messages.contains(where: \.hasImages), await !canSee(model) {
            if messages.last?.hasImages == true { throw MacError.noVision(model) }
            messages = messages.map(\.withoutImages)
        }
        var model = model
        var tools = await offeredTools(model: model, search: search, library: library)
        let turns = BridgeAPI.messages(messages)
        let question = LibraryLookup.question(in: messages)
        // This reply's calls are numbered on from the history's, as `BridgeAPI.messages` will
        // number them when the chat is sent again: the turns stay byte for byte what was streamed.
        let callsBefore = BridgeAPI.callCount(messages)
        var metrics = ConnectMetrics()
        let first: URLSession.AsyncBytes
        do {
            (first, _) = try await open(turns, tools: tools, thinking: thinking, model: model, metrics: metrics, retry: true)
        } catch MacError.modelChanged {
            // Another device switched the Mac to another model: that one answers, once.
            await resolve()
            guard !modelName.isEmpty, modelName != model else { throw MacError.noModel }
            model = modelName
            tools = await offeredTools(model: model, search: search, library: library)
            metrics = ConnectMetrics()
            (first, _) = try await open(turns, tools: tools, thinking: thinking, model: model, metrics: metrics, retry: true)
        }
        let maxRounds = tools.contains { $0.function.name == LibraryLookup.searchToolName } ? Self.libraryRounds : Self.searchRounds
        let request = Request(route: route, model: model, timings: timings)  // after `open`, which may have re-resolved
        let stream = AsyncThrowingStream<Generation, Error> { continuation in
            let task = Task {
                do {
                    var bytes = first
                    var turns = turns
                    var rounds = 0
                    var lookupsMade = 0
                    var callsMade = callsBefore
                    var answerNow = false
                    var hasText = false
                    var total = GenerationStats()
                    var sent = ContinuousClock.now
                    while true {
                        var pending: [Int: BridgeAPI.PendingCall] = [:]  // tool calls, by index
                        var finished = false
                        var firstToken: ContinuousClock.Instant?
                        lines: for try await line in bytes.lines {
                            guard line.hasPrefix("data:") else { continue }
                            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            if payload == "[DONE]" { finished = true; break lines }
                            guard let chunk = try? JSONDecoder().decode(BridgeAPI.Chunk.self, from: Data(payload.utf8)) else { continue }
                            if let error = chunk.error { throw MacError.server(error.message ?? "Splash failed") }
                            if let usage = chunk.usage {
                                // The prompt of the last round is the whole chat as the model last saw it.
                                total.promptTokens = usage.prompt_tokens ?? total.promptTokens
                                total.generatedTokens += usage.completion_tokens ?? 0
                            }
                            guard let choice = chunk.choices?.first else { continue }
                            if let delta = choice.delta {
                                if let t = delta.reasoning_content ?? delta.reasoning, !t.isEmpty {
                                    if firstToken == nil { firstToken = .now }
                                    continuation.yield(.thinking(t))
                                }
                                if let t = delta.content, !t.isEmpty {
                                    if firstToken == nil { firstToken = .now }
                                    hasText = true
                                    continuation.yield(.text(t))
                                }
                                for call in delta.tool_calls ?? [] {
                                    let i = call.index ?? pending.count
                                    var p = pending[i] ?? BridgeAPI.PendingCall()
                                    if let id = call.id, !id.isEmpty { p.id = id }
                                    if let name = call.function?.name, !name.isEmpty { p.name = name }
                                    p.arguments += call.function?.arguments ?? ""
                                    pending[i] = p
                                }
                            }
                            if let reason = choice.finish_reason {
                                finished = true  // the usage chunk may follow
                                // No `max_tokens` is sent: a reply cut for length ran out of context.
                                if reason == "length" { total.stopReason = .contextFull }
                            }
                        }
                        // Ended without finishing: Stop, or the Mac (its Splash, its bridge) went away.
                        guard finished else {
                            try Task.checkCancellation()
                            throw MacError.refused("\(computerName) stopped before the answer was finished.")
                        }
                        let end = ContinuousClock.now
                        if rounds == 0 {
                            // URLSession reports the connection's metrics as the task ends.
                            timings.connectSeconds = await metrics.connectSeconds(waitingUpTo: .milliseconds(300))
                        }
                        // The wait for the first token (loading and reading) and the writing, over the rounds.
                        total.promptSeconds += ((firstToken ?? end) - sent).seconds
                        total.generateSeconds += firstToken.map { (end - $0).seconds } ?? 0
                        // Only the tools offered are run: a call to another is left out, and so are
                        // lookups past the reply's limit (the model is then asked to answer).
                        let names = answerNow ? [] : Set(tools.map(\.function.name))
                        let calls = pending.sorted { $0.key < $1.key }.map(\.value).filter { names.contains($0.name) }
                        let searchCalls = calls.filter { $0.search != nil }
                        let lookupCalls = Array(calls.filter { $0.lookup != nil }.prefix(LibraryLookup.lookupLimit - lookupsMade))
                        guard total.stopReason != .contextFull, rounds < maxRounds, !searchCalls.isEmpty || !lookupCalls.isEmpty else {
                            // A call that couldn't be read, and nothing said: not an empty answer.
                            if !hasText, !pending.isEmpty, total.stopReason != .contextFull {
                                throw MacError.refused("The model tried to look something up and didn't manage it. Try again.")
                            }
                            request.timings = timings
                            continuation.yield(.done(total))
                            break
                        }
                        rounds += 1
                        var searches: [WebSearch] = []
                        for call in searchCalls {
                            guard let search = call.search else { continue }
                            try Task.checkCancellation()
                            continuation.yield(.searching(search.query))
                            var result = await WebSearcher.search(search.query, topic: search.topic)
                            result.round = rounds
                            searches.append(result)
                            continuation.yield(.searched(result))
                        }
                        var lookups: [LibraryLookup] = []
                        for call in lookupCalls {
                            guard var asked = call.lookup else { continue }
                            asked.round = rounds
                            lookupsMade += 1
                            try Task.checkCancellation()
                            continuation.yield(.looking(Self.lookingText(asked)))
                            let result = await self.lookUp(asked, question: question)
                            try Task.checkCancellation()
                            lookups.append(result)
                            continuation.yield(.looked(result))
                        }
                        // Numbered and shaped as `BridgeAPI.messages` sends the reply back later.
                        let ids = BridgeAPI.callIDs(after: callsMade, count: searches.count + lookups.count)
                        callsMade += ids.count
                        turns += BridgeAPI.toolMessages(
                            searches: searches, searchIDs: Array(ids.prefix(searches.count)),
                            lookups: lookups, lookupIDs: Array(ids.dropFirst(searches.count)))
                        // Out of rounds or lookups: the same tools, so the prompt stays the one the
                        // chat is sent with again, but none may be called (`tool_choice` none).
                        answerNow = rounds >= maxRounds || lookupsMade >= LibraryLookup.lookupLimit
                        try Task.checkCancellation()
                        sent = .now
                        (bytes, _) = try await self.open(
                            turns, tools: tools, answerNow: answerNow, thinking: thinking, model: request.model,
                            metrics: ConnectMetrics(), retry: true)
                    }
                    continuation.finish()
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish()  // Stop, not a failure
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    if error is URLError { route = .unknown }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (stream, request)
    }

    /// Searches a reply may run before it has to answer.
    nonisolated static let searchRounds = 3
    /// Rounds of calls when the library is offered: search, read, maybe a second search or a
    /// section, then the answer.
    nonisolated static let libraryRounds = 4

    /// The tools a request offers: web search with `search`, the library's two with `library` and
    /// this Mac's library ready, and none for a model the bridge doesn't list with `tools`.
    private func offeredTools(model: String, search: Bool, library: Bool) async -> [BridgeAPI.Tool] {
        guard search || library, !model.isEmpty, await canUseTools(model) else { return [] }
        var tools: [BridgeAPI.Tool] = []
        if search { tools.append(.webSearch) }
        if library, hasLibrary, let sources = self.library?.searchedSources.map(\.title) {
            tools += [.searchLibrary(sources: sources), .readArticle]
        }
        return tools
    }

    /// Where requests go on the current route: through Lantern's tailnet node when that's the route.
    var session: URLSession {
        if slot == .paired, case .tailnet(_, viaApp: false) = route { return tailnet.session ?? MacPairing.session(slot) }
        return MacPairing.session(slot)
    }

    /// Whether a model can see images, as the bridge listed it. A model it didn't list counts as without.
    func canSee(_ model: String) async -> Bool {
        await capabilities(of: model)?.contains("vision") == true
    }

    /// Sends the chat. With `answerNow`, the tools are still declared (they're part of the
    /// prompt) but none may be called.
    private func open(
        _ turns: [BridgeAPI.Message], tools: [BridgeAPI.Tool], answerNow: Bool = false, thinking: Thinking, model: String,
        metrics: ConnectMetrics, retry: Bool
    ) async throws -> (URLSession.AsyncBytes, URLResponse) {
        guard let host = route.host, var request = MacPairing.request(host, "/v1/chat/completions", timeout: 120, slot: slot) else {  // between bytes, not overall
            throw Self.refusal.withLock { [slot] in $0[slot] } ?? MacError.unreachable
        }
        guard !model.isEmpty else { throw MacError.noModel }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Only a model listed as thinking is told how much: "high" (Splash's default) with Think
        // First, else "none", which the bridge makes "minimal" (Inkling thinks a little anyway).
        let thinks = capabilityCache[model]?.contains("thinking") == true
        let effort: String? = !thinks || cannotThink.contains(model) ? nil : thinking != .off ? "high" : "none"
        request.httpBody = try JSONEncoder().encode(BridgeAPI.Request(
            model: model, messages: turns, reasoning_effort: effort,
            tools: tools.isEmpty ? nil : tools, tool_choice: answerNow && !tools.isEmpty ? "none" : nil))
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: metrics)
            guard let code = (response as? HTTPURLResponse)?.statusCode, code == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                // The bridge and the model server explain themselves in a small JSON body.
                var body = Data()
                for try await byte in bytes.prefix(4096) { body.append(byte) }
                let error = try? JSONDecoder().decode(BridgeAPI.ErrorBody.self, from: body)
                let message = error?.message
                if code == 409, error?.code == "model_changed" { throw MacError.modelChanged(error?.detail?.model ?? "") }
                if code == 400, error?.code == "context_length_exceeded" || message?.contains("exceeds the context window") == true {
                    throw MacError.contextFull(model)
                }
                if code == 400, answerNow, message?.localizedCaseInsensitiveContains("tool_choice") == true {
                    // A server that can't keep the tools from being called: asked without them.
                    return try await open(turns, tools: [], thinking: thinking, model: model, metrics: metrics, retry: retry)
                }
                if code == 400, effort != nil, message?.localizedCaseInsensitiveContains("reason") == true
                    || message?.localizedCaseInsensitiveContains("think") == true {
                    cannotThink.insert(model)  // not a thinking model: ask again without it, once
                    return try await open(turns, tools: tools, answerNow: answerNow, thinking: thinking, model: model, metrics: metrics, retry: retry)
                }
                throw MacError.http(code, model: model, message: message)
            }
            return (bytes, response)
        } catch let error as URLError where MacPairing.isUntrusted(error, slot: slot) {
            throw MacError.untrusted  // never retried: it isn't the paired computer
        } catch let error as URLError where error.code != .cancelled && retry {
            await resolve()
            return try await open(turns, tools: tools, answerNow: answerNow, thinking: thinking, model: model, metrics: metrics, retry: false)
        }
    }

    /// Whether the bridge lists the model as able to call tools.
    func canUseTools(_ model: String) async -> Bool {
        await capabilities(of: model)?.contains("tools") == true
    }

    /// One of the Mac's models, from the bridge's `/v1/models`: its name, context and what it can
    /// do ("vision", "tools", "thinking").
    nonisolated struct ServedModel: Hashable, Sendable {
        let name: String
        let contextLength: Int?
        var capabilities: Set<String> = []
    }

    /// What the Mac said: the models it serves, or none and why (`notServing`), and its catalog
    /// (nil from a bridge before 0.3.0).
    nonisolated struct Served: Sendable {
        var models: [ServedModel]
        var notServing: String?
        var catalog: BridgeAPI.Catalog? = nil
    }

}

// MARK: - The computer

/// The serving Mac, as Settings' "On Your Computers" shows it. One computer for now:
/// its two addresses (`lanKey`, `tailnetKey`), the model new chats use (`modelKey`) and its name
/// (`computerNameKey`).
extension MacLink {
    /// The name the computer was added with ("Mac Studio"); without one it comes from the host.
    nonisolated static let computerNameKey = "mac.name"

    static var lanHost: String { UserDefaults.standard.string(forKey: lanKey) ?? defaultLAN }
    static var tailnetHost: String { UserDefaults.standard.string(forKey: tailnetKey) ?? defaultTailnet }
    /// Whether there is a paired Mac at all: "Unpair" leaves both addresses empty.
    static var isConfigured: Bool { MacPairing.isPaired && (normalized(lanHost) != nil || normalized(tailnetHost) != nil) }

    /// "Mac Studio": the stored name, else one from the home-network or tailnet host.
    static var computerName: String {
        computerName(stored: UserDefaults.standard.string(forKey: computerNameKey), lan: lanHost, tailnet: tailnetHost)
    }

    /// This slot's addresses and name.
    var lanHost: String { slot == .paired ? Self.lanHost : defaults.string(forKey: keys.lan) ?? "" }
    var tailnetHost: String { slot == .paired ? Self.tailnetHost : "" }
    var isConfigured: Bool {
        _ = configuration
        return MacPairing.isPaired(slot) && (Self.normalized(lanHost) != nil || Self.normalized(tailnetHost) != nil)
    }
    var computerName: String {
        if slot == .own { return "This Mac" }
        return catalog?.name.flatMap { $0.isEmpty ? nil : $0 } ?? Self.computerName
    }

    nonisolated static func computerName(stored: String?, lan: String, tailnet: String) -> String {
        if let stored = stored?.trimmingCharacters(in: .whitespaces), !stored.isEmpty { return stored }
        return derivedName(fromHost: lan) ?? derivedName(fromHost: tailnet) ?? "Computer"
    }

    /// "Annes-Mac-Studio.local" → "Mac Studio", "annes-mac-studio.tail1234.ts.net:11434" →
    /// "Mac Studio", "devbox" → "Devbox". Nil for an IP address or nothing.
    nonisolated static func derivedName(fromHost host: String) -> String? {
        let label = shortName(host)
        guard !label.isEmpty, !label.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }) else { return nil }
        return prettyName(label)
    }

    /// "Anne’s Mac Studio" or "Annes-Mac-Studio" → "Mac Studio": the owner's name in front
    /// goes, from the product on stays. Anything else is just capitalized.
    nonisolated static func prettyName(_ raw: String) -> String {
        var words = raw.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " }).map(String.init)
        let products = ["mac", "macbook", "imac", "macmini", "macpro"]
        if let i = words.firstIndex(where: { products.contains($0.lowercased()) }), i > 0 {
            words.removeFirst(i)
        } else if let i = words.firstIndex(where: { $0.hasSuffix("’s") || $0.hasSuffix("'s") }), i < words.count - 1 {
            words.removeFirst(i + 1)
        }
        let spelled = ["mac": "Mac", "macbook": "MacBook", "imac": "iMac", "macmini": "Mac mini", "macpro": "Mac Pro", "mini": "mini"]
        return words.map { spelled[$0.lowercased()] ?? $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// A host's first label, without scheme or port: "annes-mac-studio.tail1234.ts.net:11434"
    /// → "annes-mac-studio". An IP address stays whole.
    nonisolated static func shortName(_ host: String) -> String {
        var h = host.trimmingCharacters(in: .whitespaces)
        if let r = h.range(of: "://") { h = String(h[r.upperBound...]) }
        if h.hasPrefix("[") { return h }  // IPv6
        if h.filter({ $0 == ":" }).count == 1, let colon = h.firstIndex(of: ":") { h = String(h[..<colon]) }
        if h.allSatisfy({ $0.isNumber || $0 == "." }) { return h }
        return h.split(separator: ".").first.map(String.init) ?? h
    }

    /// The same computer's names, compared: "Anne’s Mac Studio" (its Bonjour name),
    /// "Annes-Mac-Studio.local" and "annes-mac-studio.tail….ts.net" all give "annes-mac-studio".
    nonisolated static func slug(_ name: String) -> String {
        let base = name.contains(" ") ? name : shortName(name)
        return base.lowercased()
            .replacingOccurrences(of: "’", with: "").replacingOccurrences(of: "'", with: "")
            .split(whereSeparator: { $0 == " " || $0 == "_" || $0 == "-" }).joined(separator: "-")
    }

    /// Whether a host is on the tailnet (a MagicDNS name or a 100.64/10 address).
    nonisolated static func isTailnetHost(_ host: String) -> Bool {
        var h = host.trimmingCharacters(in: .whitespaces).lowercased()
        if let r = h.range(of: "://") { h = String(h[r.upperBound...]) }
        if h.filter({ $0 == ":" }).count == 1, let colon = h.firstIndex(of: ":") { h = String(h[..<colon]) }
        if h.hasSuffix(".ts.net") { return true }
        let parts = h.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    /// Saves the computer's addresses and name; the route is checked again before it's next used.
    func configure(name: String?, lan: String, tailnet: String) {
        defaults.set(lan.trimmingCharacters(in: .whitespaces), forKey: keys.lan)
        if let key = keys.tailnet { defaults.set(tailnet.trimmingCharacters(in: .whitespaces), forKey: key) }
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            defaults.set(name.trimmingCharacters(in: .whitespaces), forKey: keys.name)
        } else {
            defaults.removeObject(forKey: keys.name)
        }
        configuration += 1
        resolving = nil
        route = .unknown
        routeIsStale = true
        notServing = nil
        catalog = nil
        capabilityCache = [:]
        cannotThink = []
        ModelSelection.shared.linkChanged()
    }

    /// Forgets the computer: no addresses, no name, no models.
    func removeComputer() {
        MacPairing.forget(slot)
        configure(name: nil, lan: "", tailnet: "")
        models = []
        modelName = ""
        defaults.removeObject(forKey: keys.knownModels)
        defaults.removeObject(forKey: keys.model)
    }

    /// The bridge on the current route and what it serves: "Lantern Bridge 0.2.0 · Splash 1.7.3".
    func bridgeVersion() async -> String? {
        guard let host = route.host else { return nil }
        return await Self.version(host, session: session, slot: slot)
    }

    /// The bridge's version and Splash's at a host, or nil if nothing answers there.
    static func version(_ host: String?, session: URLSession, timeout: TimeInterval = 2.5, slot: MacPairing.Slot = .paired) async -> String? {
        guard let host, var request = MacPairing.request(host, "/lantern/v1/info", timeout: timeout, slot: slot) else { return nil }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let info = try? JSONDecoder().decode(BridgeAPI.Info.self, from: data) else { return nil }
        return (["Lantern Bridge \(info.version)"] + (info.splash?.version.map { ["Splash \($0)"] } ?? []))
            .joined(separator: " · ")
    }

    /// What a model can do ("thinking", "vision", "tools"), as the bridge listed it; the list is
    /// asked for again for a model it didn't have.
    func capabilities(of model: String) async -> Set<String>? {
        if let known = capabilityCache[model] { return known }
        guard let host = route.host, let listing = await Self.listing(host, session: session, slot: slot) else { return nil }
        for m in listing.models { capabilityCache[m.name] = m.capabilities }
        return capabilityCache[model]
    }
}

nonisolated enum MacError: LocalizedError {
    case unreachable, noModel, http(Int, model: String, message: String?), server(String), noVision(String)
    /// The Mac serves another model now (another device switched it): the one it names.
    case modelChanged(String)
    /// The bridge turned a request down, in its own words (switching or downloading a model), or
    /// what went wrong in a sentence of ours.
    case refused(String)
    /// The computer turned down the access key, or answered with a certificate other than the paired one.
    case notPaired, untrusted
    /// The bridge answered but Splash isn't serving: starting (an empty or "starting" message),
    /// or why it failed.
    case notServing(String)
    /// The chat no longer fits the model's context (Splash's `context_length_exceeded`).
    case contextFull(String)

    var errorDescription: String? {
        switch self {
        case .unreachable: "Can't reach the Mac over the home network or the tailnet. Check that it's on and Lantern is running there."
        case .noModel: "The Mac isn't running a model. Pick one in Settings › Models."
        case .refused(let message): message
        case .modelChanged(let model): "The Mac switched to \(MacLink.displayName(model)). Try again."
        case .http(404, let model, _):
            "The Mac doesn't serve \(MacLink.displayName(model)) any more."
        case .http(400, _, let message): "The Mac couldn't use this request: \(message ?? "bad request")."
        case .notPaired, .http(401, _, _):
            "This device isn't paired with the Mac. In Lantern on the Mac, choose Pair a Device and scan the code, or enter it here."
        case .untrusted:
            "The computer didn't prove it's the Mac Lantern was paired with, so nothing was sent. If you set it up again, pair again."
        case .http(403, _, _): "The Mac refused the connection."
        case .http(503, _, let message): Self.notServingText(message ?? "")
        case .notServing(let message): Self.notServingText(message)
        case .http(429, _, _): "The Mac is busy. Try again in a moment."
        case .http(502, _, _): "Splash on the Mac didn't answer. It restarts by itself; try again in a moment."
        case .http(let code, let model, let message) where code >= 500:
            "The Mac failed to run \(MacLink.displayName(model))\(message.map { ": \($0)" } ?? " (HTTP \(code))")."
        case .http(let code, _, let message): "The Mac answered with HTTP \(code)\(message.map { ": \($0)" } ?? "")."
        case .server(let message): "Splash on the Mac: \(message)"
        case .noVision(let model): "\(MacLink.displayName(model)) on the Mac can't see images."
        case .contextFull(let model): "This chat is too long for \(MacLink.displayName(model)) to read in one go."
        }
    }

    /// The bridge's 503: "The model is starting." while Splash loads, else why it failed.
    static func isStarting(_ message: String) -> Bool {
        message.isEmpty || message.localizedCaseInsensitiveContains("starting")
    }

    static func notServingText(_ message: String) -> String {
        isStarting(message) ? (message.isEmpty ? "The Mac is starting the model. Try again in a moment." : "\(message) Try again in a moment.")
            : "The model isn't running on the Mac: \(message)"
    }

    var kind: ReplyErrorKind {
        switch self {
        case .unreachable: .macUnreachable
        case .noModel, .http(404, _, _), .modelChanged: .macNoModel
        case .contextFull: .contextFull
        case .http, .server, .noVision, .notPaired, .untrusted, .notServing, .refused: .macFailed
        }
    }
}

/// Catches a request's URLSession metrics, for how long opening the connection took.
nonisolated final class ConnectMetrics: NSObject, URLSessionTaskDelegate, Sendable {
    /// Whether URLSession has reported yet, and the connect time (nil for a reused connection).
    private let state = OSAllocatedUnfairLock<(reported: Bool, seconds: Double?)>(initialState: (false, nil))

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        // From asking to having a connection: DNS, TCP and (on the tailnet) the path to the Mac.
        var value: Double?
        if let t = metrics.transactionMetrics.last, !t.isReusedConnection,
           let start = t.fetchStartDate, let end = t.connectEndDate ?? t.requestStartDate {
            value = end.timeIntervalSince(start)
        }
        let result = value
        state.withLock { $0 = (true, result) }
    }

    /// The figure once URLSession has delivered it (as the task ends), or nil after `limit`.
    func connectSeconds(waitingUpTo limit: Duration) async -> Double? {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            let (reported, value) = state.withLock { $0 }
            if reported { return value }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return nil
    }
}

extension Duration {
    nonisolated var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

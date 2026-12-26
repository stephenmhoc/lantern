// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import LlamaKit

/// A Mac's models as Settings › Models lists them, and what can be done with them: switch the Mac
/// to another (`select`), download one (`download`), stop a download. All through the bridge's
/// device API (`/lantern/v1/models…`, Bridge/README.md), which answers with the catalog again.
extension MacLink {
    var place: ModelPlace { slot == .own ? .thisMac : .pairedMac }

    /// The bridge's catalog as rows; [] until it has answered. A bridge before 0.3.0 has no catalog:
    /// its one model, ready.
    var available: [AvailableModel] {
        guard let catalog else {
            // This Mac's own models are known before its bridge answers: never an empty section.
            if slot == .own { return Self.builtInCatalog.map { $0.row(place: place) } }
            return models.map {
                AvailableModel(place: place, id: $0, name: MacLink.displayName($0), state: .ready,
                               isCurrent: true, isDownloaded: true)
            }
        }
        let outdated = ["missing", "outdated"].contains(catalog.splash?.state ?? "")
        let homebrew = catalog.splash?.homebrew ?? true
        return catalog.models.map { m in
            // A row a newer (or any) Splash fixes has a Download that updates Splash first.
            let updates = m.updateSplash == true
            let state: AvailableModel.State = switch m.state {
            case "serving": .ready
            case "loading": .loading
            case "installed": .installed
            case "downloading": .downloading(m.progress)
            case "unsupported" where updates:
                // "Needs Splash 1.7.6 or later" is what Download fixes; anything else is how the
                // last try went ("Splash 1.7.5 is the newest Homebrew has…").
                Self.unsupportedText(m).hasPrefix("Needs") ? .notDownloaded : .failed(Self.unsupportedText(m))
            case "unsupported": .unavailable(Self.unsupportedText(m))
            case "failed": m.installed == true ? .installed : .failed(m.message ?? "The download failed.")
            default:
                if updates || !outdated { .notDownloaded }
                else if !homebrew { .unavailable("Needs Splash, which needs Homebrew") }
                else { .unavailable(slot == .own ? "Needs Splash: install it below" : "Needs Splash on that Mac") }
            }
            var row = AvailableModel(
                place: place, id: m.id, name: m.name.isEmpty ? MacLink.displayName(m.id) : m.name, state: state,
                bytes: m.downloadBytes, isCurrent: m.current ?? (m.id == catalog.current),
                isDownloaded: m.installed ?? ["serving", "loading", "installed"].contains(m.state))
            row.updatesSplash = updates
            row.variant = m.variant.flatMap { $0.isEmpty ? nil : $0 }
            if m.state == "downloading" || m.phase != nil, let message = m.message, !message.isEmpty { row.note = message }
            return row
        }
    }

    /// The models a Mac can serve, as Bridge/catalog.go lists them (keep the two the same): this
    /// Mac's rows until its bridge answers with its catalog. A model's variants share `family`,
    /// most memory first; the Mac offers the first its memory fits.
    struct BuiltInModel {
        let id: String, family: String, name: String, variant: String?, bytes: Int64, minMemoryGB: Int

        func row(place: ModelPlace) -> AvailableModel {
            var row = AvailableModel(place: place, id: id, name: name, state: .pending, bytes: bytes)
            row.variant = variant
            return row
        }
    }

    static let builtInModels = [
        BuiltInModel(id: "unsloth/Inkling-2-Mini-GGUF:UD-Q4_K_M", family: "inkling", name: "Inkling 2 Mini", variant: nil,
                     bytes: 18_000_000_000, minMemoryGB: 36),
        BuiltInModel(id: "unsloth/Inkling-2-Mini-GGUF:UD-IQ3_XXS", family: "inkling", name: "Inkling 2 Mini", variant: "compact",
                     bytes: 13_000_000_000, minMemoryGB: 24),
        BuiltInModel(id: "unsloth/Inkling-2-Mini-GGUF:UD-Q2_K_XL", family: "inkling", name: "Inkling 2 Mini", variant: "compact",
                     bytes: 10_800_000_000, minMemoryGB: 16),
        BuiltInModel(id: "unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M", family: "qwen4", name: "Qwen 4 35B-A3B", variant: nil,
                     bytes: 37_000_000_000, minMemoryGB: 24),
    ]

    /// What this Mac offers: per model, the variant its memory fits.
    static var builtInCatalog: [BuiltInModel] {
        let memoryGB = Int(ProcessInfo.processInfo.physicalMemory / (1 << 30))
        var families: Set<String> = []
        return builtInModels.filter { m in
            guard m.minMemoryGB <= memoryGB, !families.contains(m.family) else { return false }
            families.insert(m.family)
            return true
        }
    }

    /// Splash on this Mac, as its row in Settings › Models shows it.
    struct SplashRow: Equatable {
        enum Action: Equatable { case install, update, getHomebrew }
        /// "Installed", "Update available", "Not installed", "Installing…".
        var status: String
        /// "1.7.3", once installed.
        var version: String? = nil
        /// Under it: how the last install failed, or the installer's last line.
        var detail: String?
        var action: Action?
        var working = false
    }

    /// Nil until the bridge answers.
    var splashRow: SplashRow? {
        guard let splash = catalog?.splash else { return nil }
        let version = splash.version.flatMap { $0.isEmpty ? nil : $0 }
        let homebrew = splash.homebrew ?? true
        let fix: SplashRow.Action? = homebrew ? nil : .getHomebrew
        let needsNewer = available.contains(where: needsSplashUpdate)
        switch splash.state {
        case "missing":
            return SplashRow(status: "Not installed", detail: splashInstallError, action: fix ?? .install)
        case "installing":
            let line = (splash.message ?? "").trimmingCharacters(in: .whitespaces)
            return SplashRow(status: version == nil ? "Installing…" : "Updating…", version: version,
                             detail: line.isEmpty ? nil : line, working: true)
        case "outdated":
            return SplashRow(status: "Update needed", version: version, detail: splashInstallError, action: fix ?? .update)
        default:
            return SplashRow(status: needsNewer ? "Update available" : "Installed", version: version,
                             detail: needsNewer ? splashInstallError : nil, action: needsNewer ? fix ?? .update : nil)
        }
    }

    /// "Needs Splash 1.7.6 or later", as the bridge words it (without its ": update Splash.", which
    /// the row's Update Splash button says), else in general.
    private static func unsupportedText(_ m: BridgeAPI.Catalog.Model) -> String {
        var message = (m.message ?? "").trimmingCharacters(in: .whitespaces)
        for tail in [": update Splash.", ", update Splash.", ". Update Splash.", " update Splash."] where message.hasSuffix(tail) {
            message = String(message.dropLast(tail.count))
        }
        if message.hasSuffix(".") { message.removeLast() }
        if !message.isEmpty, message.count <= 120 { return message }
        if let gb = m.minMemoryGb, gb > 0, m.message?.localizedCaseInsensitiveContains("memory") == true {
            return "Needs \(gb) GB of memory"
        }
        return "Needs a newer Splash"
    }

    /// How the last Install or Update Splash failed on this Mac, until one works.
    var splashInstallError: String? {
        catalog?.splash?.installError.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether a model row's problem is fixed by updating Splash.
    func needsSplashUpdate(_ model: AvailableModel) -> Bool {
        if model.updatesSplash { return true }
        guard case .unavailable(let why) = model.state else { return false }
        return why.localizedCaseInsensitiveContains("splash")
    }

    /// Why this Mac's models can't answer now, or nil when one is running (or loading: the row
    /// and the banner say so).
    var problem: MacProblem? {
        #if targetEnvironment(macCatalyst)
        if slot == .own {
            switch MacServer.shared.state {
            case .needsApproval: return .loginItems
            case .failed(let message): return .failed(message)
            case .off: return MacServer.canServe ? .starting : .failed(MacServer.whyNot ?? "This Mac can't run models.")
            case .starting: return .starting
            case .running: break
            }
            if MacServer.shared.isOutdated { return .helperOutdated }
            if !isConfigured || route.host == nil && route != .unreachable { return .starting }
        }
        #endif
        if slot == .paired, !isConfigured { return .notPaired }
        if route == .unreachable { return .unreachable }
        guard let catalog else {
            // An older bridge: its 503 says why it serves nothing.
            if let notServing, !MacError.isStarting(notServing) { return .failed(notServing) }
            return nil
        }
        let homebrew = catalog.splash?.homebrew ?? true
        switch catalog.splash?.state {
        case "missing": return .splashMissing(homebrew: homebrew)
        case "outdated": return .splashOutdated(homebrew: homebrew)
        case "installing": return .installingSplash(catalog.splash?.message ?? "")
        case "failed" where catalog.currentModel?.state != "loading":
            return .failed(catalog.splash?.message.flatMap { $0.isEmpty ? nil : $0 } ?? "Splash stopped.")
        default: break
        }
        guard let current = catalog.currentModel else { return .noModel }
        switch current.state {
        case "serving", "loading": return nil
        case "failed" where current.installed == true: return .failed(current.message ?? "\(current.name) couldn't start.")
        case "failed": return .notDownloaded(id: current.id, name: current.name)
        case "unsupported": return .splashOutdated(homebrew: homebrew)
        case "downloading": return .downloading(name: current.name, progress: current.progress)
        case "not_installed": return .notDownloaded(id: current.id, name: current.name)
        default: return .noModel
        }
    }

    /// The model Splash is starting, by name, while it does.
    var loadingModel: String? {
        guard let current = catalog?.currentModel, current.state == "loading" else { return nil }
        return current.name
    }

    /// What the Mac is doing while it starts the model: "Unloading Inkling 2 Mini…", then
    /// "Loading Qwen 4 35B-A3B…" (a bridge before 0.3.2: "Loading <name>…").
    var loadingText: String? {
        guard let current = catalog?.currentModel, current.state == "loading" else { return nil }
        if let message = current.message, !message.isEmpty { return message }
        return "Loading \(current.name)…"
    }

    var canSwitch: Bool { catalog?.canSwitch ?? false }

    // MARK: The library

    /// The Mac's library, as its catalog last said (nil before it answered, from a bridge before
    /// 0.4.0, and for a Mac whose bridge has none).
    var library: BridgeAPI.Catalog.Library? { catalog?.library }

    /// Whether this Mac's models can look things up in its library now: it's ready and has a
    /// source to search. Whether a reply does also needs the chat's switch and a model with tools.
    var hasLibrary: Bool { library.map { $0.isReady && !$0.searchedSources.isEmpty } ?? false }

    /// What a reply's status says while a lookup runs: "Searching your library for “frostbite”",
    /// "Reading “Frostbite”" (the title guessed from the id's path), "Reading “Treatment” in “Frostbite”".
    nonisolated static func lookingText(_ lookup: LibraryLookup) -> String {
        if lookup.isSearch { return "Searching your library for “\(lookup.query ?? "")”" }
        let id = lookup.id ?? ""
        let path = id.split(separator: "/", maxSplits: 1).last.map(String.init) ?? id
        let last = path.split(separator: "/").last.map(String.init) ?? path
        let name = (last.removingPercentEncoding ?? last).replacingOccurrences(of: "_", with: " ")
        if let section = lookup.section { return "Reading “\(section)” in “\(name)”" }
        return "Reading “\(name)”"
    }

    /// Runs a lookup a model asked for in this Mac's library (`POST /lantern/v1/library/search` or
    /// `/read`, on this link's route and session) and returns it with what came back, or why it
    /// failed. Never throws: a failed lookup is told to the model, which answers anyway. `length`:
    /// a read's characters, more for a person (`ArticleReader`) than for a model.
    /// `question`: what the person asked, which a search picks passages for.
    func lookUp(_ asked: LibraryLookup, question: String? = nil, length: Int = LibraryLookup.readLength) async -> LibraryLookup {
        var lookup = asked
        let path = asked.isSearch ? "/lantern/v1/library/search" : "/lantern/v1/library/read"
        // The bridge's own deadlines are 6 s for a search and 10 s for a read; the rest is the trip.
        guard let host = route.host, var request = MacPairing.request(host, path, timeout: asked.isSearch ? 15 : 20, slot: slot) else {
            lookup.error = "\(computerName) can't be reached."
            return lookup
        }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = asked.isSearch
                ? try JSONEncoder().encode(BridgeAPI.LibrarySearchRequest(
                    query: asked.query ?? "", question: question, length: question == nil ? nil : LibraryLookup.macPassageLength))
                : try JSONEncoder().encode(BridgeAPI.LibraryReadRequest(id: asked.id ?? "", section: asked.section, length: length))
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                let body = try? JSONDecoder().decode(BridgeAPI.ErrorBody.self, from: data)
                lookup.error = switch code {
                case 404 where asked.isRead: body?.message ?? "There's no such article in the library."
                case 504: body?.message ?? "The library took too long to answer."
                case 401: "This device isn't paired with \(computerName) any more."
                default: body?.message.flatMap { $0.isEmpty ? nil : $0 } ?? "The library answered with HTTP \(code)."
                }
                if code == 404, asked.isRead { lookup.sections = Self.sections(inError: data) }
                return lookup
            }
            if asked.isSearch {
                let answer = try JSONDecoder().decode(BridgeAPI.LibrarySearchAnswer.self, from: data)
                lookup.results = answer.results.map {
                    LibraryLookup.Result(id: $0.id, title: $0.title, source: $0.source ?? "", excerpt: $0.excerpt ?? "")
                }
                if answer.passages == true { lookup.passages = true }
            } else {
                let answer = try JSONDecoder().decode(BridgeAPI.LibraryReadAnswer.self, from: data)
                lookup.title = answer.title
                lookup.sourceTitle = answer.source
                lookup.text = answer.text ?? ""
                lookup.sections = answer.sections.flatMap { $0.isEmpty ? nil : $0 }
                lookup.total = answer.total
            }
        } catch is DecodingError {
            lookup.error = "The library's answer couldn't be read."
        } catch {
            lookup.error = "\(computerName) couldn't be reached."
        }
        return lookup
    }

    /// The sections a 404 for a missing section lists, so the model can pick again: in the error
    /// object or beside it.
    private nonisolated static func sections(inError data: Data) -> [String]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let list = ((object["error"] as? [String: Any])?["sections"] as? [String]) ?? (object["sections"] as? [String])
        return list?.isEmpty == false ? list : nil
    }

    /// Asks the Mac for its catalog now (finding it first, if need be).
    func refreshCatalog() async {
        guard isConfigured else { return }
        guard let host = route.host else {
            await resolve()
            return
        }
        if let listing = await MacLink.listing(host, session: session, timeout: 4, slot: slot) {
            apply(listing)
        } else {
            await resolve()
        }
    }

    /// Switches the Mac to another of its models, for every device that uses it.
    func select(model id: String) async throws {
        try await post("/lantern/v1/models/select", id: id)
    }

    /// Starts downloading a model on the Mac (Splash's installer); progress comes with the catalog.
    /// `updateSplash`: the bridge installs or updates Splash first, then downloads it, on its own.
    func download(model id: String, updateSplash: Bool = false) async throws {
        try await post("/lantern/v1/models/download", id: id, updateSplash: updateSplash)
    }

    func cancelDownload(model id: String) async {
        try? await post("/lantern/v1/models/cancel-download", id: id)
    }

    private struct ModelRequest: Encodable {
        let id: String
        var updateSplash: Bool?
        enum CodingKeys: String, CodingKey { case id, updateSplash = "update_splash" }
    }

    private func post(_ path: String, id: String, updateSplash: Bool = false) async throws {
        if route.host == nil { await resolve() }
        guard let host = route.host, var request = MacPairing.request(host, path, timeout: 15, slot: slot) else {
            throw MacError.unreachable
        }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(ModelRequest(id: id, updateSplash: updateSplash ? true : nil))
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code < 300 else {
            let body = try? JSONDecoder().decode(BridgeAPI.ErrorBody.self, from: data)
            if code == 404, body?.code == nil, catalog == nil {
                throw MacError.refused("This Mac's Lantern is too old to switch models. Update it.")
            }
            throw MacError.refused(body?.message ?? "The Mac answered with HTTP \(code).")
        }
        if let fresh = try? BridgeAPI.decoder.decode(BridgeAPI.Catalog.self, from: data) {
            apply(MacLink.served(fresh))
        } else {
            await refreshCatalog()
        }
    }
}

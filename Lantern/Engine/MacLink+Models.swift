import Foundation

/// A Mac's models as Settings › Model lists them, and what can be done with them: switch the Mac
/// to another (`select`), download one (`download`), stop a download. All through the bridge's
/// device API (`/lantern/v1/models…`, Bridge/README.md), which answers with the catalog again.
extension MacLink {
    var place: ModelPlace { slot == .own ? .thisMac : .pairedMac }

    /// The bridge's catalog as rows; [] until it has answered. A bridge before 0.3.0 has no catalog:
    /// its one model, ready.
    var available: [AvailableModel] {
        guard let catalog else {
            return models.map {
                AvailableModel(place: place, id: $0, name: MacLink.displayName($0), state: .ready,
                               isCurrent: true, isDownloaded: true)
            }
        }
        let outdated = ["missing", "outdated"].contains(catalog.splash?.state ?? "")
        return catalog.models.map { m in
            let state: AvailableModel.State = switch m.state {
            case "serving": .ready
            case "loading": .loading
            case "installed": .installed
            case "downloading": .downloading(m.progress)
            case "unsupported": .unavailable(Self.unsupportedText(m))
            case "failed": m.installed == true ? .installed : .failed(m.message ?? "The download failed.")
            default: outdated ? .unavailable("Needs Splash") : .notDownloaded
            }
            var row = AvailableModel(
                place: place, id: m.id, name: m.name.isEmpty ? MacLink.displayName(m.id) : m.name, state: state,
                bytes: m.downloadBytes, isCurrent: m.current ?? (m.id == catalog.current),
                isDownloaded: m.installed ?? ["serving", "loading", "installed"].contains(m.state))
            if let gb = m.minMemoryGb, gb > 0, !row.isDownloaded, case .notDownloaded = state {
                row.state = .unavailable("Needs \(gb) GB of memory")
            }
            return row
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
        if !message.isEmpty, message.count <= 60 { return message }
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

    var canSwitch: Bool { catalog?.canSwitch ?? false }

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
    func download(model id: String) async throws {
        try await post("/lantern/v1/models/download", id: id)
    }

    func cancelDownload(model id: String) async {
        try? await post("/lantern/v1/models/cancel-download", id: id)
    }

    private func post(_ path: String, id: String) async throws {
        if route.host == nil { await resolve() }
        guard let host = route.host, var request = MacPairing.request(host, path, timeout: 15, slot: slot) else {
            throw MacError.unreachable
        }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["id": id])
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

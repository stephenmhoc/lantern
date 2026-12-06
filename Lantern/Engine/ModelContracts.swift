// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Where a model runs: on this device, on the paired Mac, or (a Mac) on this Mac's own Splash.
nonisolated enum ModelPlace: String, Hashable, Sendable {
    case device, pairedMac, thisMac
}

/// A model as Settings › Models lists it: one of this device's Gemmas, or one in a Mac's catalog.
/// Built by `ModelStore.available` and `MacLink.available`.
struct AvailableModel: Identifiable, Hashable, Sendable {
    enum State: Hashable, Sendable {
        /// Can answer now: downloaded here, or serving on its Mac.
        case ready
        /// On a Mac: downloaded, not loaded.
        case installed
        /// On a Mac: Splash starting it.
        case loading
        case notDownloaded
        case downloading(Double?)
        /// On device only.
        case paused(Double)
        /// "Needs a newer Splash".
        case unavailable(String)
        /// On this Mac before its bridge has answered: known only from the built-in catalog.
        case pending
        case failed(String)
    }

    let place: ModelPlace
    /// `CatalogModel.id`, or the bridge's model id.
    let id: String
    let name: String
    /// On a Mac: a smaller variant of the model, shown beside its name ("compact": Inkling 2 Mini on
    /// a 16 or 24 GB Mac). The name stays the model's, everywhere else too.
    var variant: String?
    var state: State
    var bytes: Int64?
    var isCurrent = false
    var isDownloaded = false
    /// On a Mac: its Download installs or updates Splash first (the bridge does both).
    var updatesSplash = false
    /// On a Mac: what a download is doing before its progress ("Updating Splash…").
    var note: String?
    var uid: String { "\(place.rawValue):\(id)" }

    /// What the row says under the name: "4.2 GB · Downloaded", "Downloading 42%", "Loading…".
    var footnote: String {
        let size = bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        switch state {
        case .ready:
            if place == .device { return [size, "Downloaded"].compactMap(\.self).joined(separator: " · ") }
            return "Running"
        case .installed:
            if let note { return note }  // "Paused while Qwen 4 35B-A3B is prepared."
            return [size, "Downloaded"].compactMap(\.self).joined(separator: " · ")
        case .loading: return note ?? "Loading…"  // "Unloading Inkling 2 Mini…", "Loading Qwen 4 35B-A3B…"
        case .notDownloaded:
            if updatesSplash { return [size, "Updates Splash first"].compactMap(\.self).joined(separator: " · ") }
            return size ?? "Not downloaded"
        case .pending: return [size, "Checking…"].compactMap(\.self).joined(separator: " · ")
        // On a Mac, a download without progress is queued behind another, or waits for Splash.
        case .downloading(let p):
            if let p { return "Downloading \(Int(p * 100))%" }
            return note ?? (place == .device ? "Downloading…" : "Waiting…")
        case .paused(let p): return "Paused at \(Int(p * 100))%"
        case .unavailable(let why): return why
        case .failed(let why): return why
        }
    }

    /// Whether picking it makes it answer: it's here (on a Mac: downloaded, perhaps loading).
    var canSelect: Bool {
        switch state {
        case .ready, .installed, .loading: true
        default: isDownloaded
        }
    }
}

/// Why a Mac's models can't answer right now, in the words Settings and the chat's banner use.
enum MacProblem: Hashable, Sendable {
    case notPaired, unreachable, starting, loginItems
    /// This Mac's helper is from an older Lantern, still running.
    case helperOutdated
    case splashMissing(homebrew: Bool), splashOutdated(homebrew: Bool), installingSplash(String)
    /// Splash is installed but serves nothing: no model picked (Stop Serving).
    case noModel
    /// The Mac's current model isn't downloaded yet (a fresh Mac): downloading it starts serving it.
    case notDownloaded(id: String, name: String)
    /// The Mac's current model is downloading (nil: queued); it starts serving once it's here.
    case downloading(name: String, progress: Double?)
    case failed(String)

    var title: String {
        switch self {
        case .notPaired: "Pair your Mac to use its models"
        case .unreachable: "Can't reach the Mac"
        case .starting: "Starting…"
        case .loginItems: "Turn Lantern on in Login Items"
        case .helperOutdated: "Lantern's helper needs a restart"
        case .splashMissing: "Splash isn't installed"
        case .splashOutdated: "Splash needs an update"
        case .installingSplash: "Installing Splash…"
        case .noModel: "No model is running"
        case .notDownloaded(_, let name): "Download \(name) to start serving"
        case .downloading(let name, let p): p.map { "Downloading \(name) · \(Int($0 * 100))%" } ?? "\(name) is waiting to download"
        case .failed(let message): message
        }
    }
}

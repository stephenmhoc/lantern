// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import LlamaKit
import Observation

/// Keeps this device's Gemmas on disk and downloads them: each model's weights, drafter and
/// vision projector, as one download with one progress. Several may be here; the one picked in
/// Settings › Models answers (`model`, from `ModelSelection`). The files live in Documents,
/// excluded from backups. `Downloads` fetches them, also while Lantern is closed.
///
/// A model counts as downloaded once its weights are here at their exact size with a GGUF header;
/// its drafter and projector follow quietly if they're missing. Nothing here deletes a model
/// but `remove`; files of models earlier versions ran are deleted at launch.
@Observable
final class ModelStore: DownloadOwner {
    static let shared = ModelStore()

    /// How far along a model's download is.
    enum State: Equatable {
        case missing
        /// Fraction of all the model's bytes.
        case downloading(Double)
        /// Stopped part-way, by the user or the network. Resuming carries on from there.
        case paused(Double)
        case failed(String)
        case ready
    }

    /// The Gemmas this device runs, best first.
    let offered = CatalogModel.offered
    /// The on-device model that answers (or would, with a Gemma picked).
    var model: CatalogModel { ModelSelection.shared.deviceModel }
    /// Whether `model` can answer: its weights are here.
    var isReady: Bool { isDownloaded(model) }
    /// Whether attached images are seen: `model`'s projector is here.
    var hasProjector: Bool { has(model.projector) }
    /// `model`'s download.
    var state: State { state(of: model) }

    /// Filenames complete on disk. Observed: every view of a model's state follows it.
    private var done: Set<String> = []
    /// Why a model's download couldn't start, by model id (no space).
    private var failures: [String: String] = [:]
    @ObservationIgnored private let downloads = Downloads.shared
    /// Extras tried since there was last Wi‑Fi: one that fails waits for the next.
    @ObservationIgnored private var extrasTried: Set<String> = []

    private init() {
        // A Mac has no model of its own: nothing is looked for, downloaded or deleted there (the
        // Mac app before this one kept its models in the same folder).
        guard !Device.isMac else { return }
        refresh()
        removeRetired()
    }

    // MARK: - Its downloads

    func wants(_ name: String) -> Bool {
        !done.contains(name) && offered.contains { $0.files.contains { $0.filename == name } }
    }

    func arrived(_ name: String, at location: URL) -> String? {
        let dest = Folders.models.appending(path: name)
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
        } catch { return error.localizedDescription }
        refresh()
        guard done.contains(name) else {
            // Arrived, but not the file it should be: say so rather than sit at 100%.
            try? FileManager.default.removeItem(at: dest)
            return "The download didn't arrive intact."
        }
        fetchExtras()
        #if !targetEnvironment(macCatalyst)
        Readiness.shared.modelArrived()
        #endif
        return nil
    }

    func freeNetworkAppeared() {
        extrasTried = []
        fetchExtras()
    }

    func url(for file: ModelFile) -> URL { Folders.models.appending(path: file.filename) }
    func has(_ file: ModelFile) -> Bool { done.contains(file.filename) }
    func isDownloaded(_ model: CatalogModel) -> Bool { has(model.weights) }

    static var freeBytes: Int64 {
        (try? Folders.models.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? 0
    }

    /// A file counts only at its exact size and with a GGUF header: a download cut short, or an
    /// error page saved in its place, is not a model.
    private func verified(_ file: ModelFile) -> Bool {
        var url = url(for: file)
        guard (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) == file.bytes,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard (try? handle.read(upToCount: 4)) == Data("GGUF".utf8) else { return false }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return true
    }

    /// Looks at what's on disk.
    func refresh() {
        guard !Device.isMac else { return }
        let found = Set(CatalogModel.all.flatMap(\.files).filter(verified).map(\.filename))
        if found != done { done = found }
    }

    /// How far along `model`'s download is.
    func state(of model: CatalogModel) -> State {
        if has(model.weights) { return .ready }
        let have = model.files.reduce(Int64(0)) { $0 + (done.contains($1.filename) ? $1.bytes : downloads.received[$1.filename] ?? 0) }
        let fraction = min(1, Double(have) / Double(model.bytes))
        if let failure = failures[model.id] { return .failed(failure) }
        let states = model.files.compactMap { downloads.states[$0.filename] }
        // One file failing doesn't stop the others: it's said once they're done.
        if states.contains(.running) { return .downloading(fraction) }
        for case .failed(let why) in states { return .failed(why) }
        return have > 0 || !states.isEmpty ? .paused(fraction) : .missing
    }

    /// Whether `model`'s download may only use Wi‑Fi, and there's none.
    func waitsForWiFi(_ model: CatalogModel) -> Bool {
        let running = model.files.map(\.filename).filter { downloads.states[$0] == .running }
        return !downloads.freeNetwork && !running.isEmpty && downloads.freeOnly.isSuperset(of: running)
    }

    /// The offered Gemmas as Settings › Models lists them.
    var available: [AvailableModel] {
        let current = ModelSelection.shared.resolved
        return offered.map { m in
            let state: AvailableModel.State = switch state(of: m) {
            case .ready: .ready
            case .missing: .notDownloaded
            case .downloading(let p): .downloading(p)
            case .paused(let p): .paused(p)
            case .failed(let why): .failed(why)
            }
            return AvailableModel(place: .device, id: m.id, name: m.name, state: state, bytes: m.bytes,
                                  isCurrent: current == .device(m.id), isDownloaded: isDownloaded(m))
        }
    }

    /// Starts, or carries on, downloading whatever of `model` isn't here yet.
    /// `cellular`: whether it may use cellular data; Get Ready's waits for Wi‑Fi.
    func download(_ model: CatalogModel, cellular: Bool = true) {
        guard !Device.isMac else { return }
        failures[model.id] = nil
        let missing = model.files.filter { !done.contains($0.filename) && downloads.states[$0.filename] != .running }
        let needed = missing.reduce(Int64(0)) { $0 + $1.bytes - (downloads.received[$1.filename] ?? 0) } + 1_000_000_000
        guard Self.freeBytes >= needed else {
            let short = ByteCountFormatter.string(fromByteCount: needed - Self.freeBytes, countStyle: .file)
            failures[model.id] = "Not enough space. Free up \(short) and try again."
            return
        }
        for file in missing { start(file, cellular: cellular) }
    }

    private func start(_ file: ModelFile, cellular: Bool = true) {
        downloads.start(.init(name: file.filename, url: file.url, bytes: file.bytes, cellular: cellular))
    }

    /// The drafter and projector of a downloaded model whose weights came without them (before
    /// they came with it, or because they failed), fetched quietly, on Wi‑Fi only.
    private func fetchExtras() {
        guard downloads.freeNetwork else { return }
        for model in offered where has(model.weights) {
            for file in [model.drafter, model.projector]
            where !done.contains(file.filename) && !downloads.isActive(file.filename) && !extrasTried.contains(file.filename) {
                guard Self.freeBytes >= file.bytes + 1_000_000_000 else { continue }
                extrasTried.insert(file.filename)
                start(file, cellular: false)
            }
        }
    }

    /// Stops `model`'s download, keeping what has arrived so `download` carries on from there.
    func pause(_ model: CatalogModel) {
        model.files.forEach { downloads.pause($0.filename) }
    }

    /// Gives up on `model`'s download: stops it and deletes what had arrived. A model already
    /// downloaded is left alone (its missing drafter or projector is what's stopped).
    func cancelDownload(_ model: CatalogModel) {
        model.files.forEach { downloads.cancel($0.filename) }
        failures[model.id] = nil
        #if !targetEnvironment(macCatalyst)
        Readiness.shared.forgetPick(model)
        #endif
        if !isDownloaded(model) {
            for file in model.files { try? FileManager.default.removeItem(at: url(for: file)) }
        }
        refresh()
    }

    /// Deletes `model`'s files. The caller unloads it first.
    func remove(_ model: CatalogModel) {
        guard !Device.isMac else { return }
        cancelDownload(model)
        for file in model.files { try? FileManager.default.removeItem(at: url(for: file)) }
        refresh()
    }

    /// Files of models earlier versions ran. Never in a debug run that picks its model (`-model`, `-e2e`).
    private func removeRetired() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-model") || arguments.contains("-e2e") { return }
        #endif
        let folder = Folders.models
        let names = CatalogModel.retiredFilenames
        Task.detached(priority: .utility) {
            for name in names { try? FileManager.default.removeItem(at: folder.appending(path: name)) }
        }
    }
}

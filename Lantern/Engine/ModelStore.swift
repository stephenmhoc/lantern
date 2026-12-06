// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import LlamaKit
import Network
import Observation

/// Keeps this device's Gemmas on disk and downloads them: each model's weights, drafter and
/// vision projector, as one download with one progress. Several may be here; the one picked in
/// Settings › Models answers (`model`, from `ModelSelection`). The files live in Documents,
/// excluded from backups. A background session, so a download carries on while Lantern is closed.
///
/// A model counts as downloaded once its weights are here at their exact size with a GGUF header;
/// its drafter and projector follow quietly if they're missing. Nothing here deletes a model
/// but `remove`; files of models earlier versions ran are deleted at launch.
@Observable
final class ModelStore: NSObject {
    static let shared = ModelStore()
    static let sessionID = "com.merimerimeri.Lantern.downloads"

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
    /// Bytes so far, per file in flight.
    private var received: [String: Int64] = [:]
    private var active: Set<String> = []
    private var resumeData: [String: Data] = [:]
    /// Why a model's download stopped, by model id.
    private var failures: [String: String] = [:]
    @ObservationIgnored private var backgroundCompletion: (() -> Void)?
    @ObservationIgnored private var backgroundEventsDone = false
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var online = false

    @ObservationIgnored private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    override private init() {
        super.init()
        // A Mac has no model of its own: nothing is looked for, downloaded or deleted there (the
        // Mac app before this one kept its models in the same folder).
        guard !Device.isMac else { return }
        refresh()
        removeRetired()
        // Reattach to downloads that kept going while the app was closed.
        let names = Set(offered.flatMap(\.files).map(\.filename))
        session.getAllTasks { tasks in
            Task { @MainActor in
                for task in tasks where task.state == .running {
                    guard let name = task.taskDescription, names.contains(name), !self.done.contains(name) else {
                        task.cancel()  // a file of a model this device doesn't offer
                        continue
                    }
                    self.active.insert(name)
                    self.received[name] = task.countOfBytesReceived
                }
            }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.online = path.status == .satisfied
                self.fetchExtras()
            }
        }
        pathMonitor.start(queue: .main)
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
        fetchExtras()
    }

    /// How far along `model`'s download is.
    func state(of model: CatalogModel) -> State {
        if has(model.weights) { return .ready }
        let have = model.files.reduce(Int64(0)) { $0 + (done.contains($1.filename) ? $1.bytes : received[$1.filename] ?? 0) }
        let fraction = min(1, Double(have) / Double(model.bytes))
        if model.files.contains(where: { active.contains($0.filename) }) { return .downloading(fraction) }
        if let failure = failures[model.id] { return .failed(failure) }
        if have > 0 || model.files.contains(where: { resumeData[$0.filename] != nil }) { return .paused(fraction) }
        return .missing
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
    func download(_ model: CatalogModel) {
        guard !Device.isMac else { return }
        failures[model.id] = nil
        let missing = model.files.filter { !done.contains($0.filename) && !active.contains($0.filename) }
        let needed = missing.reduce(Int64(0)) { $0 + $1.bytes - (received[$1.filename] ?? 0) } + 1_000_000_000
        guard Self.freeBytes >= needed else {
            let short = ByteCountFormatter.string(fromByteCount: needed - Self.freeBytes, countStyle: .file)
            failures[model.id] = "Not enough space. Free up \(short) and try again."
            return
        }
        for file in missing { start(file) }
    }

    private func start(_ file: ModelFile) {
        let task = resumeData.removeValue(forKey: file.filename).map { session.downloadTask(withResumeData: $0) }
            ?? session.downloadTask(with: file.url)
        task.taskDescription = file.filename
        task.countOfBytesClientExpectsToReceive = file.bytes
        active.insert(file.filename)
        task.resume()
    }

    /// The drafter and projector of a downloaded model whose weights came without them (before
    /// they came with it), fetched quietly when there's a network. Free to call often.
    private func fetchExtras() {
        guard online else { return }
        for model in offered where has(model.weights) && failures[model.id] == nil {
            for file in [model.drafter, model.projector] where !done.contains(file.filename) && !active.contains(file.filename) {
                guard Self.freeBytes >= file.bytes + 1_000_000_000 else { continue }
                start(file)
            }
        }
    }

    /// Stops `model`'s download, keeping what has arrived so `download` carries on from there.
    func pause(_ model: CatalogModel) {
        let names = Set(model.files.map(\.filename))
        session.getAllTasks { tasks in
            for case let task as URLSessionDownloadTask in tasks where names.contains(task.taskDescription ?? "") {
                task.cancel { data in
                    Task { @MainActor in
                        if let data, let name = task.taskDescription { self.resumeData[name] = data }
                    }
                }
            }
        }
        active.subtract(names)
    }

    /// Gives up on `model`'s download: stops it and deletes what had arrived. A model already
    /// downloaded is left alone (its missing drafter or projector is what's stopped).
    func cancelDownload(_ model: CatalogModel) {
        let names = Set(model.files.map(\.filename))
        session.getAllTasks { $0.filter { names.contains($0.taskDescription ?? "") }.forEach { $0.cancel() } }
        active.subtract(names)
        for name in names {
            received[name] = nil
            resumeData[name] = nil
        }
        failures[model.id] = nil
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

    private func model(owning filename: String) -> CatalogModel? {
        CatalogModel.all.first { $0.files.contains { $0.filename == filename } }
    }

    /// The system relaunches the app to deliver finished downloads; this runs once they're handled.
    func onBackgroundEventsDone(_ completion: @escaping () -> Void) {
        if backgroundEventsDone {
            completion()
        } else {
            backgroundCompletion = completion
        }
    }
}

extension ModelStore: URLSessionDownloadDelegate {
    // delegateQueue is .main, so these run on the main actor.

    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
        totalBytesWritten written: Int64, totalBytesExpectedToWrite _: Int64
    ) {
        guard let name = downloadTask.taskDescription else { return }
        MainActor.assumeIsolated {
            guard active.contains(name) else { return }
            received[name] = written
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {
        // The temp file is deleted when this returns, so move it here.
        guard let name = downloadTask.taskDescription else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let dest = Folders.models.appending(path: name)
        var error: String?
        if status == 200 || status == 206 {
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: location, to: dest)
            } catch let e { error = e.localizedDescription }
        } else {
            error = "The download failed (HTTP \(status))."
        }
        MainActor.assumeIsolated {
            active.remove(name)
            received[name] = nil
            refresh()
            // Arrived, but not the file it should be: say so rather than sit at 100%.
            if error == nil, !done.contains(name) {
                try? FileManager.default.removeItem(at: dest)
                error = "The download didn't arrive intact."
            }
            if let error, let model = model(owning: name), !isDownloaded(model) {
                failures[model.id] = error
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let name = task.taskDescription else { return }
        let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let cancelled = (error as? URLError)?.code == .cancelled
        MainActor.assumeIsolated {
            if let resume { resumeData[name] = resume }
            // A pause already cleared `active`; anything else stopping a file in flight is a failure.
            if active.remove(name) != nil, !cancelled, let model = model(owning: name) {
                failures[model.id] = error.localizedDescription
            }
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            backgroundEventsDone = true
            backgroundCompletion?()
            backgroundCompletion = nil
        }
    }
}

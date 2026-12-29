// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Network
import UIKit
import Observation

/// What downloads files through `Downloads`: the models (`ModelStore`), the library (`LibraryStore`).
protocol DownloadOwner: AnyObject {
    /// Whether a file still being downloaded from an earlier launch is one of this owner's, still wanted.
    func wants(_ name: String) -> Bool
    /// The whole file is at `location`, which is gone once this returns: move it. Why it's no good, or nil.
    func arrived(_ name: String, at location: URL) -> String?
    /// There's Wi‑Fi (or a cable) now, and the downloads of earlier launches are known: the time to
    /// fetch something nobody asked for.
    func freeNetworkAppeared()
}

/// Lantern's one background URL session: files by name, which carry on while the app is closed and
/// pick up where they stopped after a pause, a lost connection or a force quit.
@Observable
final class Downloads: NSObject {
    static let shared = Downloads()
    /// Also what earlier versions used, so a download they started carries on.
    static let sessionID = "com.merimerimeri.Lantern.downloads"

    enum State: Equatable {
        case running
        /// Asked to pause; what has arrived is being put aside.
        case pausing
        case paused
        case failed(String)
    }

    /// Every file that's on its way or stopped part-way.
    private(set) var states: [String: State] = [:]
    /// Bytes so far, per file. Changes a few times a second while one is arriving.
    private(set) var received: [String: Int64] = [:]

    /// Whether the network is one that isn't metered.
    private(set) var freeNetwork = false
    /// Whether there is one, and it's cellular, a hotspot or in Low Data Mode.
    private(set) var metered = false
    /// Whether there's known to be none, and how many times one has been seen: it may come and go.
    private(set) var offline = false
    @ObservationIgnored private(set) var connections = 0
    /// Whether the downloads that kept going while the app was closed have been looked up.
    private(set) var isKnown = false

    /// Files that wait for Wi‑Fi. One carried on with keeps the networks it was first allowed:
    /// they're part of what was saved of it.
    private(set) var freeOnly = Set(UserDefaults.standard.stringArray(forKey: "downloads.freeOnly") ?? []) {
        didSet { UserDefaults.standard.set(Array(freeOnly), forKey: "downloads.freeOnly") }
    }

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var tasks: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var owners: [DownloadOwner] = []
    /// Tasks this launch stopped or gave up on. Any other is a download that's wanted, though
    /// `attach` hadn't heard of it: one that ended while the app was closed.
    @ObservationIgnored private var ended: Set<Int> = []
    /// Asked for again while pausing.
    @ObservationIgnored private var wanted: [String: Request] = [:]
    /// Started from saved data: if that turns out to be no use, they start over, once.
    @ObservationIgnored private var resumed: [String: Request] = [:]
    /// When each file's `received` last changed: a few times a second is enough to draw.
    @ObservationIgnored private var counted: [String: Date] = [:]
    @ObservationIgnored private var eventsDone = false
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

    struct Request {
        var name: String
        var url: URL
        var bytes: Int64
        /// Whether it may use cellular data or a hotspot; else it waits for Wi‑Fi.
        var cellular = true
    }

    @ObservationIgnored private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    /// Picks up the downloads that kept going while the app was closed. Once, at launch, with
    /// everything that owns one.
    func attach(_ owners: [DownloadOwner]) {
        guard self.owners.isEmpty, !Device.isMac else { return }
        self.owners = owners
        for (name, bytes) in Self.stopped where owner(of: name) != nil {
            states[name] = .paused
            received[name] = bytes
        }
        session.getAllTasks { tasks in
            Task { @MainActor in
                for case let task as URLSessionDownloadTask in tasks where task.state == .running || task.state == .suspended {
                    if let name = task.taskDescription, self.tasks[name] === task { continue }  // started just now
                    guard let name = task.taskDescription, self.owner(of: name) != nil, self.tasks[name] == nil else {
                        self.ended.insert(task.taskIdentifier)
                        task.cancel()  // no longer wanted, or here twice
                        continue
                    }
                    self.tasks[name] = task
                    self.states[name] = .running
                    self.received[name] = task.countOfBytesReceived
                }
                self.isKnown = true
                self.watchNetwork()
            }
        }
    }

    private func watchNetwork() {
        monitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                guard let self else { return }
                let free = path.status == .satisfied && !path.isExpensive && !path.isConstrained
                let metered = path.status == .satisfied && !free
                if path.status == .satisfied { self.connections += 1 }
                if self.offline != (path.status != .satisfied) { self.offline.toggle() }
                if metered != self.metered { self.metered = metered }
                guard free != self.freeNetwork else { return }
                self.freeNetwork = free
                if free { self.owners.forEach { $0.freeNetworkAppeared() } }
            }
        }
        monitor.start(queue: .main)
    }

    private func owner(of name: String) -> DownloadOwner? { owners.first { $0.wants(name) } }

    private func isWanted(_ task: URLSessionTask, _ name: String) -> Bool {
        tasks[name] === task || (tasks[name] == nil && !ended.contains(task.taskIdentifier))
    }

    /// Whether `name` is on its way, or stopped part-way, and was allowed cellular data.
    func mayUseCellular(_ name: String) -> Bool { states[name] != nil && (received[name] ?? 0) > 0 && !freeOnly.contains(name) }

    func isActive(_ name: String) -> Bool { states[name] == .running || states[name] == .pausing }

    /// Starts a file, or carries on with it.
    func start(_ request: Request) {
        let name = request.name
        switch states[name] {
        case .running: return
        case .pausing: wanted[name] = request; return
        default: break
        }
        let task: URLSessionDownloadTask
        if let data = try? Data(contentsOf: Self.resumeFile(name)) {
            task = session.downloadTask(withResumeData: data)
            resumed[name] = request
        } else {
            received[name] = 0
            var http = URLRequest(url: request.url)
            http.allowsExpensiveNetworkAccess = request.cellular
            http.allowsConstrainedNetworkAccess = request.cellular
            task = session.downloadTask(with: http)
            if request.cellular { freeOnly.remove(name) } else { freeOnly.insert(name) }
        }
        Self.forget(name)
        task.taskDescription = name
        task.countOfBytesClientExpectsToReceive = request.bytes
        tasks[name] = task
        states[name] = .running
        eventsDone = false
        task.resume()
    }

    /// Stops a file, keeping what has arrived so `start` carries on from there.
    func pause(_ name: String) {
        guard states[name] == .running, let task = tasks[name] else { return }
        states[name] = .pausing
        ended.insert(task.taskIdentifier)
        task.cancel { data in
            Task { @MainActor in
                // It may have arrived, or been given up on, in the meantime.
                guard self.states[name] == .pausing, self.tasks[name] === task else { return }
                self.stop(name, data: data, as: .paused)
                if let again = self.wanted.removeValue(forKey: name) { self.start(again) }
            }
        }
    }

    /// Stops a file and forgets what had arrived.
    func cancel(_ name: String) {
        let task = tasks.removeValue(forKey: name)
        if let task { ended.insert(task.taskIdentifier) }
        clear(name)
        task?.cancel()
    }

    private func clear(_ name: String) {
        tasks[name] = nil
        states[name] = nil
        received[name] = nil
        wanted[name] = nil
        resumed[name] = nil
        Self.forget(name)
    }

    private func stop(_ name: String, data: Data?, as state: State) {
        tasks[name] = nil
        resumed[name] = nil
        states[name] = state
        if let data {
            Self.save(data, received: received[name] ?? 0, for: name)
        } else {
            received[name] = 0
        }
    }

    // MARK: - Stopped downloads, kept on disk

    private static let folder = URL.applicationSupportDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
    private static let stoppedKey = "downloads.stopped"
    /// Files stopped part-way, and how far they were.
    private static var stopped: [String: Int64] {
        (UserDefaults.standard.dictionary(forKey: stoppedKey) as? [String: NSNumber] ?? [:]).mapValues(\.int64Value)
    }

    private static func resumeFile(_ name: String) -> URL { folder.appending(path: name + ".resume") }

    private static func save(_ data: Data, received: Int64, for name: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard (try? data.write(to: resumeFile(name), options: .atomic)) != nil else { return }
        var all = stopped
        all[name] = received
        UserDefaults.standard.set(all.mapValues { NSNumber(value: $0) }, forKey: stoppedKey)
    }

    private static func forget(_ name: String) {
        try? FileManager.default.removeItem(at: resumeFile(name))
        var all = stopped
        guard all.removeValue(forKey: name) != nil else { return }
        UserDefaults.standard.set(all.mapValues { NSNumber(value: $0) }, forKey: stoppedKey)
    }

    // MARK: - In the background

    /// The system launched, or woke, the app to hand over finished downloads: returns once they're
    /// handled, when it may be suspended again.
    func backgroundEvents() async {
        if eventsDone {
            eventsDone = false
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }
}

extension Downloads: URLSessionDownloadDelegate {
    // delegateQueue is .main, so these run on the main actor.

    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
        totalBytesWritten written: Int64, totalBytesExpectedToWrite _: Int64
    ) {
        guard let name = downloadTask.taskDescription else { return }
        MainActor.assumeIsolated {
            guard tasks[name] === downloadTask else { return }
            resumed[name] = nil  // the saved data was good
            guard received[name] == nil || Date.now.timeIntervalSince(counted[name] ?? .distantPast) > 0.25 else { return }
            counted[name] = .now
            received[name] = written
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {
        guard let name = downloadTask.taskDescription else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        MainActor.assumeIsolated {
            // Given up on while its last bytes came in.
            guard isWanted(downloadTask, name) else { return }
            guard let owner = owner(of: name) else { return clear(name) }
            clear(name)
            let problem = status == 200 || status == 206
                ? owner.arrived(name, at: location) : "The download failed (HTTP \(status))."
            if let problem { states[name] = .failed(problem) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let name = task.taskDescription else { return }
        let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let cancelled = (error as? URLError)?.code == .cancelled
        MainActor.assumeIsolated {
            // `cancel` and a pause have their own ends. One from an earlier launch may not be known:
            // the app was force quit, which stops its downloads with what they had.
            guard isWanted(task, name), owner(of: name) != nil, states[name] != .pausing else { return }
            if data == nil, !cancelled, let again = resumed.removeValue(forKey: name) {
                clear(name)  // what had been saved is gone: from the start
                return start(again)
            }
            if received[name] == nil { received[name] = task.countOfBytesReceived }
            stop(name, data: data, as: cancelled ? .paused : .failed(error.localizedDescription))
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated {
            // Kept for a `backgroundEvents` still to come: only when iOS woke the app for these.
            guard !waiting.isEmpty else { return eventsDone = UIApplication.shared.applicationState == .background }
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }
}

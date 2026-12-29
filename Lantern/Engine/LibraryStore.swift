// SPDX-License-Identifier: GPL-3.0-or-later

#if !targetEnvironment(macCatalyst)
import CryptoKit
import Foundation
import LlamaKit
import Observation
import UIKit

/// A work Settings › Library offers: one of Kiwix's ZIM archives, in its edition without pictures.
nonisolated struct LibraryPack: Identifiable, Hashable, Sendable {
    /// Kiwix's name for it, the same in every edition, and the start of its articles' ids.
    let id: String
    let flavour: String
    let title: String
    let detail: String
    /// About how big it is, until Kiwix's catalog says.
    let bytes: Int64

    /// Few, and each tried with the Gemmas Lantern runs (scripts/device-library-eval.sh).
    static let all: [LibraryPack] = [
        LibraryPack(id: "wikipedia_en_medicine", flavour: "nopic", title: "WikiMed",
                    detail: "Health, illness and first aid", bytes: 1_047_708_415),
        LibraryPack(id: "nhs.uk_en_medicines", flavour: "", title: "NHS Medicines A to Z",
                    detail: "What medicines do and how to take them", bytes: 15_322_705),
        LibraryPack(id: "wikipedia_en-simple_all", flavour: "nopic", title: "Simple English Wikipedia",
                    detail: "Short, plain articles on everything", bytes: 1_094_936_257),
        LibraryPack(id: "wikivoyage_en_all", flavour: "nopic", title: "Wikivoyage",
                    detail: "Travel guides to the whole world", bytes: 278_578_172),
    ]
}

/// One edition of a pack, as Kiwix publishes it.
nonisolated struct LibraryEdition: Codable, Equatable, Sendable {
    var url: URL
    var bytes: Int64
    /// The file's SHA-256, which it must have to be used. Fetched as the download starts.
    var sha256 = ""
    var filename: String { url.lastPathComponent }
}

/// The library kept on this iPhone or iPad: which packs are here, and downloading them from Kiwix.
/// What's in `Folders.library` is the library; a file only gets there whole and checked.
@Observable
final class LibraryStore: DownloadOwner {
    static let shared = LibraryStore()

    enum State: Equatable {
        case missing
        /// Asking Kiwix for its newest edition.
        case finding
        case downloading(Double)
        /// It was asked not to use cellular data, and there's no Wi‑Fi.
        case waitingForWiFi(Double)
        case paused(Double)
        /// It's all here; making sure it's what Kiwix published.
        case checking
        case failed(String)
        case ready
    }

    let local = LocalLibrary(folder: Folders.library)
    /// The file of each pack that's here, by pack.
    private(set) var files: [String: String] = [:]
    /// What the open library says it holds, in the order it's searched.
    private(set) var sources: [LibraryInfo.Source] = []
    /// Whether there's anything to search.
    var isReady: Bool { !files.isEmpty }

    /// The editions on their way, by pack, kept so a relaunch can still check them.
    private var pending: [String: LibraryEdition] = [:]
    /// The newest editions in Kiwix's catalog, once asked.
    private var newest: [String: LibraryEdition] = [:]
    /// Packs whose newest edition is being looked up, each with its own search's mark.
    private var finding: [String: UUID] = [:]
    private var failures: [String: String] = [:]
    @ObservationIgnored private var checks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var looking: Task<Void, Never>?
    @ObservationIgnored private let downloads = Downloads.shared

    private static let pendingKey = "library.pending"
    /// Whole files not checked yet.
    private static let arrivals = Folders.library.appending(path: "Arrived", directoryHint: .isDirectory)

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.pendingKey) {
            pending = (try? JSONDecoder().decode([String: LibraryEdition].self, from: data)) ?? [:]
        }
        look()
        // Checks the app didn't live to finish.
        for (id, edition) in pending where FileManager.default.fileExists(atPath: Self.arrivals.appending(path: edition.filename).path) {
            check(id, edition)
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [local] _ in
            local.close()
        }
    }

    /// Looks at what's in the folder, and opens it anew.
    private func look() {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: Folders.library.path)) ?? []).filter { $0.hasSuffix(".zim") }.sorted()
        files = LibraryPack.all.reduce(into: [:]) { found, pack in
            found[pack.id] = names.last { $0.hasPrefix(pack.id + "_") }
        }
        local.close()
        looking?.cancel()
        looking = Task {
            let now = await local.sources()
            if !Task.isCancelled, now != sources { sources = now }
        }
    }

    // MARK: - A pack

    func state(of pack: LibraryPack) -> State {
        if checking.contains(pack.id) { return .checking }
        if finding[pack.id] != nil { return .finding }
        if let failure = failures[pack.id] { return .failed(failure) }
        if let edition = pending[pack.id] {
            let fraction = min(1, Double(downloads.received[edition.filename] ?? 0) / Double(max(1, edition.bytes)))
            switch downloads.states[edition.filename] {
            case .running:
                return !cellularAllowed.contains(pack.id) && !downloads.freeNetwork ? .waitingForWiFi(fraction) : .downloading(fraction)
            case .pausing, .paused: return .paused(fraction)
            case .failed(let why): return .failed(why)
            case nil where !downloads.isKnown: return .finding  // just launched
            case nil: break  // it stopped with nothing to carry on from
            }
        }
        return files[pack.id] == nil ? .missing : .ready
    }

    /// Its size: as published, or about, before the catalog has been read.
    func bytes(of pack: LibraryPack) -> Int64 {
        if let source = sources.first(where: { $0.id == pack.id }), let bytes = source.bytes { return bytes }
        return (pending[pack.id] ?? newest[pack.id])?.bytes ?? pack.bytes
    }

    /// Whether a newer edition than the one here is out.
    func hasUpdate(_ pack: LibraryPack) -> Bool {
        guard let file = files[pack.id], let new = newest[pack.id]?.filename else { return false }
        return new > file  // the names differ only in the edition's month
    }

    /// Packs allowed on cellular data, for this download.
    private var cellularAllowed: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "library.cellular") ?? []) {
        didSet { UserDefaults.standard.set(Array(cellularAllowed), forKey: "library.cellular") }
    }
    private var checking: Set<String> = []

    /// Whether some of it has arrived, for `download` to carry on from.
    func carriesOn(_ pack: LibraryPack) -> Bool {
        pending[pack.id].map { (downloads.received[$0.filename] ?? 0) > 0 } ?? false
    }

    /// Whether what it carries on with may use cellular data.
    func mayUseCellular(_ pack: LibraryPack) -> Bool { carriesOn(pack) && cellularAllowed.contains(pack.id) }

    /// Starts, or carries on with, a pack's download. An edition already here stays until the new
    /// one has been checked.
    func download(_ pack: LibraryPack, cellular: Bool) {
        guard finding[pack.id] == nil, !checking.contains(pack.id) else { return }
        failures[pack.id] = nil
        // Paused, or cut off: the same edition, from where it stopped, on the networks it had.
        if carriesOn(pack), let edition = pending[pack.id] {
            return start(edition, cellular: cellularAllowed.contains(pack.id))
        }
        if cellular { cellularAllowed.insert(pack.id) } else { cellularAllowed.remove(pack.id) }
        let mark = UUID()
        finding[pack.id] = mark
        Task {
            defer { if finding[pack.id] == mark { finding[pack.id] = nil } }
            do {
                var edition = try await KiwixCatalog.newest(pack)
                newest[pack.id] = edition
                edition.sha256 = try await KiwixCatalog.checksum(of: edition)
                guard finding[pack.id] == mark else { return }  // cancelled meanwhile
                let needed = edition.bytes + 500_000_000
                guard ModelStore.freeBytes >= needed else {
                    let short = ByteCountFormatter.string(fromByteCount: needed - ModelStore.freeBytes, countStyle: .file)
                    failures[pack.id] = "Not enough space. Free up \(short) and try again."
                    return
                }
                if let old = pending[pack.id], old != edition { downloads.cancel(old.filename) }
                setPending(edition, for: pack.id)
                start(edition, cellular: cellular)
            } catch let error as KiwixCatalog.Problem {
                if finding[pack.id] == mark { failures[pack.id] = error.message }
            } catch {
                guard finding[pack.id] == mark else { return }
                failures[pack.id] = (error as? URLError)?.code == .notConnectedToInternet
                    ? "You're offline. Downloading needs the internet; reading doesn't." : "Kiwix couldn't be reached. Try again."
            }
        }
    }

    private func start(_ edition: LibraryEdition, cellular: Bool) {
        downloads.start(.init(name: edition.filename, url: edition.url, bytes: edition.bytes, cellular: cellular))
    }

    func pause(_ pack: LibraryPack) {
        if let edition = pending[pack.id] { downloads.pause(edition.filename) }
    }

    /// Gives up on a download. An edition already here stays.
    func cancel(_ pack: LibraryPack) {
        finding[pack.id] = nil
        failures[pack.id] = nil
        guard let edition = pending[pack.id] else { return }
        downloads.cancel(edition.filename)
        setPending(nil, for: pack.id)
    }

    /// Deletes a pack from this device.
    func remove(_ pack: LibraryPack) {
        cancel(pack)
        deleteEditions(of: pack.id, except: nil)
        look()
    }

    private func deleteEditions(of id: String, except kept: String?) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: Folders.library.path)) ?? []
        where name.hasPrefix(id + "_") && name.hasSuffix(".zim") && name != kept {
            try? FileManager.default.removeItem(at: Folders.library.appending(path: name))
        }
    }

    private func setPending(_ edition: LibraryEdition?, for id: String) {
        pending[id] = edition
        UserDefaults.standard.set(try? JSONEncoder().encode(pending), forKey: Self.pendingKey)
    }

    /// Asks Kiwix which editions are newest, for the sizes and Update. Quiet when offline.
    func checkForUpdates() async {
        await withTaskGroup(of: (String, LibraryEdition?).self) { group in
            for pack in LibraryPack.all where newest[pack.id] == nil {
                group.addTask { (pack.id, try? await KiwixCatalog.newest(pack)) }
            }
            for await (id, edition) in group { if let edition { newest[id] = edition } }
        }
    }

    // MARK: - Its downloads

    func wants(_ name: String) -> Bool { pending.values.contains { $0.filename == name } }
    func freeNetworkAppeared() {}

    func arrived(_ name: String, at location: URL) -> String? {
        guard let (id, edition) = pending.first(where: { $0.value.filename == name }) else { return nil }
        let place = Self.arrivals.appending(path: name)
        do {
            try FileManager.default.createDirectory(at: Self.arrivals, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: place)
            try FileManager.default.moveItem(at: location, to: place)
        } catch { return error.localizedDescription }
        check(id, edition)
        return nil
    }

    /// Makes sure a file that arrived is the one Kiwix published, then adds it to the library in
    /// place of an older edition.
    private func check(_ id: String, _ edition: LibraryEdition) {
        checking.insert(id)
        let place = Self.arrivals.appending(path: edition.filename)
        checks[id] = Task {
            let intact = await Task.detached(priority: .userInitiated) { Self.sha256(of: place) == edition.sha256 }.value
            checks[id] = nil
            checking.remove(id)
            guard pending[id] == edition else { try? FileManager.default.removeItem(at: place); return }
            setPending(nil, for: id)
            guard intact else {
                try? FileManager.default.removeItem(at: place)
                failures[id] = "The download didn't arrive intact. Try again."
                return
            }
            do {
                let final = Folders.library.appending(path: edition.filename)
                try? FileManager.default.removeItem(at: final)
                try FileManager.default.moveItem(at: place, to: final)
                deleteEditions(of: id, except: edition.filename)
            } catch { failures[id] = error.localizedDescription }
            look()
        }
    }

    /// Returns once nothing is being checked.
    func checked() async {
        while let check = checks.values.first { await check.value }
    }

    /// A file's SHA-256, read a few megabytes at a time.
    private nonisolated static func sha256(of url: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        var hash = SHA256()
        do {
            // Nil at the end of the file.
            while try autoreleasepool(invoking: {
                guard let data = try file.read(upToCount: 4 << 20), !data.isEmpty else { return false }
                hash.update(data: data)
                return true
            }) {}
        } catch { return nil }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
#endif

// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import UniformTypeIdentifiers

/// A library as Settings › Library and the model picker show it: this iPhone's or iPad's own
/// (`LibraryStore`), or a Mac's, the folder of ZIM archives its bridge searches (`library` in the bridge's catalog and admin status, Bridge/README.md),
/// what state that search is in, and the sources in search order.
struct LibraryInfo: Equatable {
    enum State: String {
        case none, starting, ready, empty
        case folderMissing = "folder_missing", noAccess = "no_access", failed
    }

    struct Source: Equatable, Identifiable {
        var id: String
        var title: String
        var pages: Int?
        var bytes: Int64?
        /// "2026-08-01", as the archive's metadata has it.
        var date: String?
        /// "full", "titles" or "none" (unreadable).
        var search: String
        /// False for an older edition of an archive that's here twice.
        var searched: Bool
        var duplicate: Bool
    }

    var state: State
    /// The bridge's word on that state: why it failed, which files are still copying.
    var message: String
    /// The folder's name ("Offline"); devices never get its path.
    var folder: String
    /// The folder's path, on this Mac only (the admin status).
    var path: String?
    var sources: [Source]
    /// Files in the folder still being copied, not searched until they're done.
    var waiting = 0

    /// Sources a search reaches.
    var searchedCount: Int { sources.filter(\.searched).count }

    /// The Settings row's value and the picker's footer: "12 sources", "Starting…".
    var summary: String {
        switch state {
        case .ready: searchedCount == 1 ? "1 source" : "\(searchedCount) sources"
        case .starting: "Starting…"
        case .none: "Not Set Up"
        case .empty: waiting > 0 ? "Copying Files…" : "No Files"
        case .folderMissing: "Not Connected"
        case .noAccess, .failed: "Not Working"
        }
    }

    /// "~/Offline · 13 files · 477 GB": the path (this Mac) or the name, and what's in it.
    var folderLine: String {
        var parts: [String] = []
        if let path {
            let home = NSHomeDirectory()
            parts.append(path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path)
        }
        if !sources.isEmpty {
            parts.append(sources.count == 1 ? "1 file" : "\(sources.count) files")
            let bytes = sources.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) }
            if bytes > 0 { parts.append(Self.size(bytes)) }
            if waiting > 0 { parts.append(waiting == 1 ? "1 file still copying" : "\(waiting) files still copying") }
        }
        return parts.joined(separator: " · ")
    }

    /// "54 MB", "1.7 GB", "477 GB": three figures at most.
    static func size(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        if bytes >= 100_000_000_000 {
            return "\(Int((Double(bytes) / 1e9).rounded())) GB"
        }
        return formatter.string(fromByteCount: bytes)
    }

    /// The library of the Mac that answers on this device: the paired Mac on iPhone and iPad,
    /// whatever Settings › Models picked on a Mac. Nil without one, or one with no folder.
    static func answering(_ engine: Engine) -> LibraryInfo? {
        #if DEBUG
        if let fake = DebugLibrary.fake { return fake.state == .none ? nil : fake }
        #endif
        let link: MacLink? = Device.isMac ? ModelSelection.shared.link : (engine.mac.isConfigured ? engine.mac : nil)
        guard let link, let library = link.catalog?.library else { return nil }
        let info = LibraryInfo(library)
        return info.state == .none ? nil : info
    }

    #if !targetEnvironment(macCatalyst)
    /// This device's own, or nil with nothing downloaded.
    static var device: LibraryInfo? {
        let store = LibraryStore.shared
        guard store.isReady else { return nil }
        // Counted from the files until the library is open.
        let sources = store.sources.isEmpty
            ? LibraryPack.all.filter { store.files[$0.id] != nil }.map {
                Source(id: $0.id, title: $0.title, search: "full", searched: true, duplicate: false)
            } : store.sources
        return LibraryInfo(state: .ready, message: "", folder: "", sources: sources)
    }
    #endif

    /// "2026-08-01" as "Aug 2026".
    static func month(_ date: String) -> String? {
        let parts = date.split(separator: "-").compactMap { Int($0) }
        guard parts.count >= 2, let when = Calendar(identifier: .gregorian).date(from: DateComponents(year: parts[0], month: parts[1])) else { return nil }
        return when.formatted(.dateTime.month(.abbreviated).year())
    }

    /// The model picker's Search Your Library row, for the Mac that answers (nil: this device's Gemma).
    enum PickerRow: Equatable {
        case hidden, setUp
        case toggle(LibraryInfo)
    }

    /// Each model looks in the library where it runs. A Gemma, or a Mac's model that takes tools,
    /// gets the row: the switch when there's a library, Set Up › on this device when there's none.
    /// A model without tools, or another Mac with no library: no row.
    static func pickerRow(_ link: MacLink?) -> PickerRow {
        guard let link else {
            #if targetEnvironment(macCatalyst)
            return .hidden
            #else
            return device.map(PickerRow.toggle) ?? .setUp
            #endif
        }
        #if DEBUG
        if let fake = DebugLibrary.fake { return fake.state == .none ? (link.slot == .own ? .setUp : .hidden) : .toggle(fake) }
        #endif
        guard let catalog = link.catalog, catalog.currentModel?.tools == true else { return .hidden }
        if let library = catalog.library, library.state != "none" { return .toggle(LibraryInfo(library)) }
        return link.slot == .own ? .setUp : .hidden
    }

    #if targetEnvironment(macCatalyst)
    /// This Mac's own library, from its bridge's admin status (with the folder's path). Nil until
    /// the bridge answers, or from a bridge before the library.
    static var thisMac: LibraryInfo? {
        #if DEBUG
        if let fake = DebugLibrary.fake { return fake }
        #endif
        return MacServer.shared.status?.library.map(LibraryInfo.init)
    }
    #endif
}

extension LibraryInfo {
    init(_ library: BridgeAPI.Catalog.Library) {
        self.init(
            state: State(rawValue: library.state) ?? .failed,
            message: library.message ?? "",
            folder: library.folder ?? "",
            path: library.path,
            sources: (library.sources ?? []).map {
                Source(id: $0.id, title: $0.title, pages: $0.pages, bytes: $0.bytes, date: $0.date,
                       search: $0.search ?? "full", searched: $0.searched ?? true, duplicate: $0.duplicate ?? false)
            },
            waiting: library.waiting ?? 0)
    }
}

/// Settings › Library. On a Mac that serves: the folder of ZIM files (Change…, Show in Finder,
/// Stop Using), what's wrong with it when something is, with its one fix, and the sources in the
/// order a search reads them. Before a folder: Choose Folder…. iPhone and iPad: the packs this
/// device can keep (`PackList`). There, and on a Mac that can't run models, also the answering
/// Mac's library, to read.
struct LibraryView: View {
    @Environment(Engine.self) private var engine
    @Environment(\.openURL) private var openURL
    @State private var choosing = false
    @State private var working = false
    @State private var failure: String?
    #if targetEnvironment(macCatalyst)
    @State private var server = MacServer.shared
    #endif

    /// Whether this is the Mac whose library it is: one that runs models (`MacServer.canServe`).
    private var editable: Bool {
        #if targetEnvironment(macCatalyst)
        MacServer.canServe
        #else
        false
        #endif
    }

    private var library: LibraryInfo? {
        #if targetEnvironment(macCatalyst)
        if editable {
            _ = server.status  // observed: the admin status brings the library
            return LibraryInfo.thisMac
        }
        #endif
        return LibraryInfo.answering(engine)
    }

    /// The Mac whose library a device shows: the paired Mac.
    private var answeringLink: MacLink? {
        let link = Device.isMac ? ModelSelection.shared.link : engine.mac
        return link.flatMap { $0.slot == .paired && $0.isConfigured ? $0 : nil }
    }

    /// "this Mac", or the paired Mac's name.
    private var macName: String { editable ? "this Mac" : answeringLink?.computerName ?? "your Mac" }

    var body: some View {
        Form {
            #if !targetEnvironment(macCatalyst)
            PackList()
            #endif
            if let library, library.state != .none {
                folderSection(library)
                sourcesSection(library)
            } else if editable {
                welcome
            } else if Device.isMac {
                Section {
                    Text(answeringLink == nil
                         ? "Libraries are kept on a Mac that runs models. Once Lantern answers from one with a library, it shows here."
                         : "\(macName) has no library.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Library")
        .navigationBarTitleDisplayMode(.inline)
        #if targetEnvironment(macCatalyst)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { run { try await MacServer.shared.setLibraryFolder(url.path) } }
        }
        #endif
        .task {
            // The paired Mac's catalog while the page is open: the state moves on its own.
            guard !editable else { return }
            while !Task.isCancelled {
                await answeringLink?.refreshCatalog()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    // MARK: - Sections

    /// Before a folder: what the library is, and the one button.
    private var welcome: some View {
        Section {
            VStack(spacing: 14) {
                Image(systemName: "books.vertical.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Your Library").font(.title2.weight(.semibold))
                Text("Pick the folder with your ZIM files: offline copies of Wikipedia, Stack Overflow and more, from Kiwix.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button { choosing = true } label: {
                    Text("Choose Folder…")
                        .fontWeight(.semibold)
                        .padding(.horizontal, 8)
                        .modifier(ProminentLabel())
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .disabled(working)
                .padding(.top, 4)
                if let failure {
                    Text(failure).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            .padding(.vertical, 28)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity)
        } footer: {
            Text("Models on this Mac, and on the devices paired with it, look things up there in chats with Search Your Library on. Lantern only reads the folder.")
        }
    }

    /// The folder, and under it what's wrong with the library when something is.
    private func folderSection(_ library: LibraryInfo) -> some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(library.folder.isEmpty ? "Library" : library.folder).foregroundStyle(Color(.label))
                    let line = library.folderLine
                    if !line.isEmpty {
                        Text(line)
                            .font(.footnote)
                            .foregroundStyle(Color(.secondaryLabel))
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if editable {
                    // A folder that isn't there has Choose Folder… under it instead.
                    if library.state != .folderMissing {
                        Button("Change…") { choosing = true }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                            .disabled(working)
                    }
                    Menu {
                        if let path = library.path {
                            Button("Show in Finder", systemImage: "folder") { showInFinder(path) }
                        }
                        Button("Stop Using This Folder", systemImage: "xmark.circle", role: .destructive) {
                            run { try await stopUsing() }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                    .menuStyle(.button)
                    .buttonStyle(.borderless)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("More")
                }
            }
            .frame(minHeight: 44)
            .accessibilityElement(children: .contain)
            if library.state != .ready {
                LibraryStatusRow(library: library, editable: editable, macName: macName, working: working, run: apply)
            }
        } header: {
            Text(editable ? "Folder" : "On \(macName)")
        } footer: {
            if editable, let failure {
                Text(failure)
            } else if !editable {
                Text("The library is set up on \(macName), in Lantern's Settings › Library.")
            }
        }
    }

    @ViewBuilder private func sourcesSection(_ library: LibraryInfo) -> some View {
        if !library.sources.isEmpty {
            Section {
                ForEach(library.sources) { LibrarySourceRow(source: $0) }
            } header: {
                Text("Sources")
            } footer: {
                Text(editable
                     ? "Models on this Mac and its paired devices look things up here in chats with Search Your Library on, most specialised first. Lantern only reads this folder."
                     : "\(macName)'s models look things up here in chats with Search Your Library on.")
            }
        }
    }

    // MARK: - Actions

    private func run(_ action: @escaping () async throws -> Void) {
        working = true
        failure = nil
        Task {
            do { try await action() } catch { failure = error.localizedDescription }
            working = false
        }
    }

    private func stopUsing() async throws {
        #if targetEnvironment(macCatalyst)
        try await MacServer.shared.setLibraryFolder("")
        #endif
    }

    private func showInFinder(_ path: String) {
        UIApplication.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    }

    /// The fix a status row offers: prominent when it's the way out, plain when it's one of two.
    fileprivate enum Fix {
        case chooseFolder, privacySettings, showInFinder, tryAgain

        var title: String {
            switch self {
            case .chooseFolder: "Choose Folder…"
            case .privacySettings: "Open Privacy Settings"
            case .showInFinder: "Show in Finder"
            case .tryAgain: "Try Again"
            }
        }

        var isProminent: Bool { self == .privacySettings || self == .tryAgain }
    }

    private func apply(_ fix: Fix) {
        switch fix {
        case .chooseFolder: choosing = true
        case .privacySettings:
            openURL(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
        case .showInFinder: if let path = library?.path { showInFinder(path) }
        case .tryAgain:
            #if targetEnvironment(macCatalyst)
            run { await MacServer.shared.restartLibrary() }
            #endif
        }
    }
}

/// What's wrong with the library, under its folder: what happened, what to do, and on the Mac
/// whose library it is, the one button that does it. Not shown while the library works.
private struct LibraryStatusRow: View {
    let library: LibraryInfo
    let editable: Bool
    let macName: String
    let working: Bool
    let run: (LibraryView.Fix) -> Void

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).foregroundStyle(Color(.label))
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(Color(.secondaryLabel))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if library.state == .failed, !message.isEmpty {
                    // The library's own words, for support: selectable, after ours.
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(Color(.tertiaryLabel))
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            if editable, let fix {
                if fix.isProminent {
                    Button { run(fix) } label: {
                        Text(fix.title)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 4)
                            .modifier(ProminentLabel())
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .disabled(working)
                } else {
                    Button(fix.title) { run(fix) }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .disabled(working)
                }
            }
        }
        .frame(minHeight: 44)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var message: String { library.message.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var folder: String { library.folder.isEmpty ? "the folder" : "“\(library.folder)”" }

    @ViewBuilder private var icon: some View {
        switch library.state {
        case .starting:
            ProgressView()
        case .empty where library.waiting > 0:
            Image(systemName: "clock").font(.title2).foregroundStyle(.secondary)
        case .empty:
            Image(systemName: "tray").font(.title2).foregroundStyle(.secondary)
        case .folderMissing:
            Image(systemName: "externaldrive.badge.questionmark").font(.title2).foregroundStyle(.orange)
        case .noAccess:
            Image(systemName: "lock.fill").font(.title2).foregroundStyle(.orange)
        default:
            Image(systemName: "exclamationmark.triangle.fill").font(.title3).foregroundStyle(.orange)
        }
    }

    private var title: String {
        switch library.state {
        case .folderMissing: "\(folder.prefix(1).uppercased() + folder.dropFirst()) isn't available"
        case .noAccess: "Lantern can't read \(folder)"
        case .empty where library.waiting > 0:
            library.waiting == 1 ? "1 file is still copying" : "\(library.waiting) files are still copying"
        case .empty: "No ZIM files in \(folder)"
        case .starting: "Opening the library…"
        case .failed: "Lantern couldn't read the library"
        case .none, .ready: ""
        }
    }

    private var detail: String? {
        switch library.state {
        case .folderMissing:
            editable ? "Connect the drive with your library, or choose another folder." : "Connect the drive with the library to \(macName)."
        case .noAccess:
            editable ? "Allow Lantern under Files & Folders in Privacy & Security." : "Allow Lantern on \(macName), in Privacy & Security."
        case .empty where library.waiting > 0:
            library.waiting == 1 ? "It's added to the library once it's copied." : "They're added to the library once they're copied."
        case .empty: "Download them from Kiwix, then put them in this folder."
        case .failed: "Is its drive connected?"
        case .none, .starting, .ready: nil
        }
    }

    private var fix: LibraryView.Fix? {
        switch library.state {
        case .folderMissing: .chooseFolder
        case .noAccess: .privacySettings
        case .empty: library.path == nil || library.waiting > 0 ? nil : .showInFinder
        case .failed: .tryAgain
        case .none, .starting, .ready: nil
        }
    }
}

/// A source: its title, then how big it is and how old, or why a search doesn't read it all.
private struct LibrarySourceRow: View {
    let source: LibraryInfo.Source

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(source.title).foregroundStyle(source.searched ? Color(.label) : Color(.secondaryLabel))
            Text(line)
                .font(.footnote)
                .foregroundStyle(Color(.secondaryLabel))
                .monospacedDigit()
        }
        .padding(.vertical, 1)
        .accessibilityElement(children: .combine)
    }

    private var line: String {
        var parts: [String] = []
        if source.duplicate {
            parts.append("Older copy · not searched")
        } else if source.search == "none" {
            parts.append("Can't be read")
        } else if !source.searched {
            parts.append("Not searched")
        } else if source.search == "titles" {
            parts.append("Titles only")
        }
        if source.searched, let pages = source.pages {
            parts.append(pages == 1 ? "1 page" : "\(Self.count(pages)) pages")
        }
        if let bytes = source.bytes, bytes > 0 { parts.append(LibraryInfo.size(bytes)) }
        if let date = source.date.flatMap(LibraryInfo.month) { parts.append(date) }
        return parts.joined(separator: " · ")
    }

    /// 7,012, 71.7K, 104K, 10.9M.
    private static func count(_ n: Int) -> String {
        n < 10_000 ? n.formatted() : n.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
    }
}

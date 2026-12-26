// SPDX-License-Identifier: GPL-3.0-or-later

#if !targetEnvironment(macCatalyst)
import SwiftUI

/// Settings › Library's part for this iPhone or iPad: the packs, each with its one button or how
/// far along it is. What's here can be removed by swipe or menu.
struct PackList: View {
    @State private var store = LibraryStore.shared
    @State private var downloads = Downloads.shared
    /// Asked about before using cellular data or a hotspot.
    @State private var metered: LibraryPack?
    @State private var removing: LibraryPack?

    var body: some View {
        Section {
            ForEach(LibraryPack.all) { row($0) }
        } header: {
            Text("On This \(Device.name)")
        } footer: {
            Text("""
                With Search Your Library on, Gemma looks things up here before it answers and shows you what it read. \
                It works with no internet. To look something up yourself, use the search field in Chats.

                From [Kiwix](https://kiwix.org), without pictures. Wikipedia and Wikivoyage text is under \
                [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/); NHS pages are Crown copyright, under the \
                [Open Government Licence](https://www.nationalarchives.gov.uk/doc/open-government-licence/version/3/).
                """)
        }
        .task { await store.checkForUpdates() }
    }

    private func row(_ pack: LibraryPack) -> some View {
        let state = store.state(of: pack)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(pack.title).foregroundStyle(Color(.label))
                Text(pack.detail)
                    .font(.footnote)
                    .foregroundStyle(Color(.secondaryLabel))
                Text(line(pack, state))
                    .font(.footnote)
                    .foregroundStyle(Color(.secondaryLabel))
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            trailing(pack, state)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .contextMenu {
            switch state {
            case .downloading, .paused, .waitingForWiFi, .failed: cancelButton(pack)
            default: EmptyView()
            }
            if store.files[pack.id] != nil {
                Button("Remove from This \(Device.name)", systemImage: "trash", role: .destructive) { removing = pack }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if store.files[pack.id] != nil {
                // Not `.destructive`: that takes the row away at once, and the question with it.
                Button("Remove", systemImage: "trash") { removing = pack }.tint(.red)
            }
        }
        .confirmationDialog("Remove \(pack.title)?", isPresented: shown($removing, pack), titleVisibility: .visible) {
            Button("Remove", role: .destructive) { store.remove(pack) }
        } message: {
            Text("This frees \(LibraryInfo.size(store.bytes(of: pack))). You can download it again.")
        }
        .confirmationDialog("Download without Wi‑Fi?", isPresented: shown($metered, pack), titleVisibility: .visible) {
            Button("Download Now") { store.download(pack, cellular: true) }
            Button("Wait for Wi‑Fi") { store.download(pack, cellular: false) }
        } message: {
            Text("\(pack.title) is \(LibraryInfo.size(store.bytes(of: pack))), and you're not on Wi‑Fi.")
        }
    }

    private func shown(_ item: Binding<LibraryPack?>, _ pack: LibraryPack) -> Binding<Bool> {
        Binding(get: { item.wrappedValue == pack }, set: { if !$0 { item.wrappedValue = nil } })
    }

    private func cancelButton(_ pack: LibraryPack) -> some View {
        Button("Cancel Download", systemImage: "xmark", role: .destructive) { store.cancel(pack) }
    }

    /// Its size and edition, or how the download is going.
    private func line(_ pack: LibraryPack, _ state: LibraryStore.State) -> String {
        let bytes = store.bytes(of: pack), size = LibraryInfo.size(bytes)
        func soFar(_ p: Double) -> String { "\(LibraryInfo.size(Int64(Double(bytes) * p))) of \(size)" }
        return switch state {
        case .missing: size
        case .finding: "Finding the newest edition…"
        case .downloading(let p): soFar(p)
        case .waitingForWiFi(let p): p > 0 ? "Waiting for Wi‑Fi · \(soFar(p))" : "Waiting for Wi‑Fi · \(size)"
        case .paused(let p): "Paused · \(soFar(p))"
        case .checking: "Checking the download…"
        case .failed(let why): why
        case .ready:
            [size, store.sources.first { $0.id == pack.id }?.date.flatMap(LibraryInfo.month).map { "\($0) edition" }]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    @ViewBuilder private func trailing(_ pack: LibraryPack, _ state: LibraryStore.State) -> some View {
        switch state {
        case .missing: CapsuleButton("Download") { download(pack) }.accessibilityLabel("Download \(pack.title)")
        case .failed: CapsuleButton("Try Again") { download(pack) }
        case .paused: CapsuleButton("Resume") { download(pack) }
        case .downloading(let p), .waitingForWiFi(let p):
            DownloadProgress(fraction: p) { store.pause(pack) }.accessibilityLabel("Pause download")
        case .finding, .checking: ProgressView().frame(width: 44, height: 44)
        case .ready where store.hasUpdate(pack): CapsuleButton("Update") { download(pack) }
        case .ready:
            Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint).accessibilityLabel("On this \(Device.name)")
        }
    }

    private func download(_ pack: LibraryPack) {
        if downloads.metered, !store.carriesOn(pack) { metered = pack } else { store.download(pack, cellular: false) }
    }
}
#endif

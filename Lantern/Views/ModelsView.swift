// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Settings › Models: the one model that answers every chat on this device (`ModelSelection`).
/// This device's Gemmas, this Mac's own models (on a Mac that can run them), and the paired Mac's.
/// A downloaded model is picked with a tap; one that isn't has one Download button. A Mac runs one
/// model at a time: picking another of its models switches it, for every device that uses it.
struct ModelsView: View {
    @Environment(Engine.self) private var engine
    @Environment(ModelStore.self) private var store
    @State private var selection = ModelSelection.shared
    @State private var removing: CatalogModel?
    @State private var problem: String?
    /// The Mac row being switched to, while the Mac takes it.
    @State private var switching: String?

    var body: some View {
        List {
            if !Device.isMac {
                Section {
                    ForEach(store.available, id: \.uid) { row($0) }
                } header: {
                    Text("On This \(Device.name)")
                } footer: {
                    Text("Downloaded models answer with no connection at all. Only the one you pick is loaded.")
                }
            }
            #if targetEnvironment(macCatalyst)
            if let own = engine.thisMac {
                Section {
                    if MacServer.canServe {
                        MacSectionStatus(link: own)
                        ForEach(own.available, id: \.uid) { row($0, link: own) }
                    }
                } header: {
                    Text("On This Mac")
                } footer: {
                    if let why = MacServer.whyNot {
                        Text(why)
                    } else {
                        Text(Self.switchFooter("This Mac"))
                    }
                }
                if MacServer.canServe {
                    // What runs those models, on its own: its version and its one fix.
                    Section {
                        SplashRowView(link: own)
                    } header: {
                        Text("Splash")
                    } footer: {
                        Text("Splash runs the models on this Mac. Lantern installs and updates it with Homebrew, and a model that needs a newer Splash updates it when you download it.")
                    }
                }
            }
            #endif
            pairedSection
        }
        .navigationTitle("Models")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // The Macs' catalogs, while the page is open: downloads and switches move on their own.
            while !Task.isCancelled {
                await withTaskGroup(of: Void.self) { group in
                    for link in links { group.addTask { await link.refreshCatalog() } }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .confirmationDialog(
            "Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { model in
            Button("Remove Download", role: .destructive) { Task { await engine.removeModel(model) } }
        } message: { model in
            Text("This frees \(Self.size(model.bytes)) on this \(Device.name). You can download it again whenever you like.")
        }
        .alert("Couldn't Do That", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    private var links: [MacLink] {
        var all: [MacLink] = []
        if let own = engine.thisMac, Device.isMac { all.append(own) }
        if engine.mac.isConfigured { all.append(engine.mac) }
        return all
    }

    @ViewBuilder private var pairedSection: some View {
        let mac = engine.mac
        if mac.isConfigured {
            Section {
                MacSectionStatus(link: mac)
                ForEach(mac.available, id: \.uid) { row($0, link: mac) }
                if mac.available.isEmpty, mac.problem == nil {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Asking \(mac.computerName)…").foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("On \(mac.computerName)")
            } footer: {
                if mac.catalog != nil, !mac.canSwitch {
                    Text("\(mac.computerName) runs a model Lantern doesn't manage, so it can't be switched from here.")
                } else if mac.available.count > 1 {
                    Text(Self.switchFooter(mac.computerName))
                }
            }
        } else {
            Section {
                NavigationLink(value: Device.isMac ? SettingsPage.otherMac : SettingsPage.connections) {
                    Label(Device.isMac ? "Pair Another Mac…" : "Pair Your Mac…", systemImage: "desktopcomputer")
                }
            } header: {
                Text(Device.isMac ? "Another Mac" : "Your Mac")
            } footer: {
                Text(Device.isMac ? "Use the models another Mac runs, at home or over your tailnet."
                     : "Use your Mac's larger models from this \(Device.name), at home or over your tailnet.")
            }
        }
    }

    private static func switchFooter(_ mac: String) -> String {
        "\(mac) runs one model at a time. Picking another switches it for every device that uses it."
    }

    // MARK: - A row

    private func isSelected(_ model: AvailableModel) -> Bool {
        let resolved = selection.resolved
        switch model.place {
        case .device: return resolved == .device(model.id)
        case .pairedMac, .thisMac: return resolved.place == model.place && model.isCurrent
        }
    }

    private func row(_ model: AvailableModel, link: MacLink? = nil) -> some View {
        let selected = isSelected(model)
        let catalogModel = CatalogModel.with(id: model.id)
        // Only a model that can be picked is a button: a row's Download button stays its own.
        return HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    if let variant = model.variant {
                        Text("\(Text(model.name).foregroundStyle(Color(.label))) \(Text("· \(variant)").foregroundStyle(Color(.secondaryLabel)))")
                    } else {
                        Text(model.name).foregroundStyle(Color(.label))
                    }
                    HStack(spacing: 6) {
                        if model.state == .loading || switching == model.uid {
                            ProgressView().controlSize(.mini)
                        }
                        Text(switching == model.uid ? "Switching…" : model.footnote)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    }
                    .font(.footnote)
                    .foregroundStyle(Color(.secondaryLabel))
                }
                Spacer(minLength: 8)
                trailing(model, link: link, selected: selected)
            }
            .contentShape(.rect)
            .frame(minHeight: 44)
        .onTapGesture { if model.canSelect, switching == nil { pick(model, link: link) } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(model.canSelect ? (selected ? [.isButton, .isSelected] : .isButton) : [])
        .accessibilityAction { if model.canSelect, switching == nil { pick(model, link: link) } }
        .contextMenu {
            if let catalogModel, model.isDownloaded {
                Button("Remove Download", systemImage: "trash", role: .destructive) { removing = catalogModel }
            }
            if let catalogModel, case .paused = model.state {
                Button("Cancel Download", systemImage: "xmark", role: .destructive) { store.cancelDownload(catalogModel) }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if let catalogModel, model.isDownloaded {
                Button("Remove", systemImage: "trash", role: .destructive) { removing = catalogModel }
            }
        }
    }

    @ViewBuilder
    private func trailing(_ model: AvailableModel, link: MacLink?, selected: Bool) -> some View {
        switch model.state {
        case .notDownloaded:
            capsule("Download") { download(model, link: link) }
                .accessibilityLabel("Download \(model.name)")
        case .failed where !model.isDownloaded:
            capsule("Try Again") { download(model, link: link) }
        case .paused:
            capsule("Resume") { download(model, link: link) }
        case .downloading(let p):
            DownloadProgress(fraction: p) {
                if let catalogModel = CatalogModel.with(id: model.id) {
                    store.pause(catalogModel)
                } else if let link {
                    Task { await link.cancelDownload(model: model.id) }
                }
            }
            .accessibilityLabel(model.place == .device ? "Pause download" : "Stop download")
        case .pending:
            // This Mac's helper hasn't answered yet: what it will offer, not yet usable.
            capsule("Download") {}
                .disabled(true)
                .accessibilityLabel("Download \(model.name)")
        default:
            if selected {
                Image(systemName: "checkmark")
                    .fontWeight(.semibold)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
            }
        }
    }

    private func capsule(_ title: String, action: @escaping () -> Void) -> some View {
        CapsuleButton(title, action: action)
    }

    // MARK: - Actions

    private func pick(_ model: AvailableModel, link: MacLink?) {
        guard model.canSelect else { return }
        guard let link else {
            selection.select(.device(model.id))
            return
        }
        let choice: ModelSelection.Choice = link.slot == .own ? .thisMac : .pairedMac
        if model.isCurrent {
            selection.select(choice)
            return
        }
        switching = model.uid
        Task {
            do {
                try await link.select(model: model.id)
                selection.select(choice)
            } catch {
                problem = error.localizedDescription
            }
            switching = nil
        }
    }

    private func download(_ model: AvailableModel, link: MacLink?) {
        if let catalogModel = CatalogModel.with(id: model.id), link == nil {
            store.download(catalogModel)
            return
        }
        guard let link else { return }
        Task {
            do { try await link.download(model: model.id, updateSplash: model.updatesSplash) } catch { problem = error.localizedDescription }
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Splash on this Mac, which runs its models: its version and whether it's installed, with the one
/// button that fixes it (Install, Update, or Get Homebrew without Homebrew), the installer's last
/// line while it works, and how the last install failed. Until the helper answers: "Checking…".
private struct SplashRowView: View {
    let link: MacLink
    @Environment(\.openURL) private var openURL
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        let splash = link.splashRow
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(splash?.version.map { "Splash \($0)" } ?? "Splash").foregroundStyle(Color(.label))
                HStack(spacing: 6) {
                    if splash?.working == true { ProgressView().controlSize(.mini) }
                    Text(splash?.status ?? "Checking…").monospacedDigit()
                }
                .font(.footnote)
                .foregroundStyle(Color(.secondaryLabel))
                if let detail = failure ?? splash?.detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(Color(.secondaryLabel))
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            if let action = splash?.action {
                Button { run(action) } label: {
                    Text(title(action))
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 4)
                        .modifier(ProminentLabel())
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(working)
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }

    private func title(_ action: MacLink.SplashRow.Action) -> String {
        switch action {
        case .install: "Install"
        case .update: "Update"
        case .getHomebrew: "Get Homebrew"
        }
    }

    private func run(_ action: MacLink.SplashRow.Action) {
        if action == .getHomebrew {
            openURL(URL(string: "https://brew.sh")!)
            return
        }
        #if targetEnvironment(macCatalyst)
        working = true
        failure = nil
        Task {
            do { try await MacServer.shared.installSplash() } catch { failure = error.localizedDescription }
            working = false
        }
        #endif
    }
}

/// A download's progress as a ring with a stop square in it, as the App Store has: a tap pauses
/// (this device) or stops (a Mac).
struct DownloadProgress: View {
    let fraction: Double?
    let stop: () -> Void

    var body: some View {
        Button(action: stop) {
            ZStack {
                Circle().stroke(Color(.systemFill), lineWidth: 2.5)
                if let fraction {
                    Circle()
                        .trim(from: 0, to: max(0.02, fraction))
                        .stroke(.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.3), value: fraction)
                } else {
                    ProgressView().controlSize(.small)
                }
                Image(systemName: "stop.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tint)
            }
            .frame(width: 26, height: 26)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .accessibilityValue(fraction.map { "\(Int($0 * 100)) percent" } ?? "")
    }
}

/// A row's one button: Download, Resume, Try Again.
struct CapsuleButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 4)
                .modifier(ProminentLabel())
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
    }
}

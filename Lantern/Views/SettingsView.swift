// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Settings' four parts and the pages pushed inside them.
enum SettingsPage: Hashable {
    /// Web Search, Personalization, Show Reply Stats, iCloud.
    case general
    /// The model that answers every chat (`ModelsView`).
    case models
    /// The paired Mac and pairing, on a Mac also what it serves, and Tailscale (`ConnectionsView`).
    case connections
    /// What models look things up in (`LibraryView`): on iPhone and iPad the packs downloaded
    /// there, on a Mac its folder of ZIM archives.
    case library
    case personalization
    /// The Mac: another Mac it uses, or pairing with one (`ComputersView`), from Connections.
    case otherMac
    /// The Mac: a code for a device to pair with (`PairDeviceView`).
    case pairDevice

    /// The part a page is in: on the Mac, the Settings window's tab.
    var part: SettingsPage {
        switch self {
        case .general, .personalization: .general
        case .models: .models
        case .connections, .otherMac, .pairDevice: .connections
        case .library: .library
        }
    }

    var title: String {
        switch self {
        case .general: "General"
        case .models: "Models"
        case .connections: "Connections"
        case .library: "Library"
        case .personalization: "Personalization"
        case .otherMac: "Another Mac"
        case .pairDevice: "Pair a Device"
        }
    }

    /// The parts' symbols: the rows on iPhone and iPad, the tabs on the Mac.
    var symbol: String {
        switch self {
        case .models: "cpu"
        case .connections: "network"
        case .library: "books.vertical"
        default: "gearshape"
        }
    }

    /// The Mac's Settings window has a tab for each. On iPhone and iPad, Library is a row only
    /// while the answering Mac has a library (`SettingsView`).
    static let parts: [SettingsPage] = [.general, .models, .connections, .library]

    @MainActor @ViewBuilder var view: some View {
        switch self {
        case .general: GeneralSettingsView()
        case .models: ModelsView()
        case .connections: ConnectionsView()
        case .library: LibraryView()
        case .personalization: PersonalizationView()
        case .otherMac: ComputersView()
        case .pairDevice:
            #if targetEnvironment(macCatalyst)
            PairDeviceView()
            #else
            EmptyView()
            #endif
        }
    }
}

/// Settings on iPhone and iPad: a sheet whose root lists the parts. (The Mac's is a window
/// with a tab for each: `SettingsWindow`.)
struct SettingsStack: View {
    @Binding var path: [SettingsPage]

    var body: some View {
        NavigationStack(path: $path) {
            SettingsView()
                .navigationDestination(for: SettingsPage.self) { $0.view }
        }
    }
}

/// The sheet's root: General, Models, Library and Connections, each with what it's set to, then which build this is.
struct SettingsView: View {
    @Environment(Engine.self) private var engine
    @Environment(\.dismiss) private var dismiss
    @State private var selection = ModelSelection.shared

    var body: some View {
        Form {
            Section {
                row(.general, value: nil)
                row(.models, value: selection.title)
                #if !targetEnvironment(macCatalyst)
                row(.library, value: (LibraryInfo.device ?? LibraryInfo.answering(engine))?.summary ?? "None")
                #endif
                row(.connections, value: engine.mac.isConfigured ? engine.mac.computerName : "Not Paired")
            } footer: {
                SettingsAbout().padding(.top, 24)
            }
        }
        .navigationTitle("Settings")
        // A header of its own, as the Settings app has: the large title, under the bar with Close.
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Close", systemImage: "xmark") { dismiss() }.tint(.primary)
            }
        }
    }

    private func row(_ page: SettingsPage, value: String?) -> some View {
        NavigationLink(value: page) {
            LabeledContent {
                if let value { Text(value) }
            } label: {
                Label(page.title, systemImage: page.symbol)
            }
        }
    }
}

/// Which Lantern this is, that it's free software (its source, the GPL and the notices), and when
/// a TestFlight build stops opening.
struct SettingsAbout: View {
    @State private var showAcknowledgements = false

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: "flame.fill").font(.title).foregroundStyle(.tint).accessibilityHidden(true)
            Text("Lantern \(Self.version)").font(.subheadline.bold()).foregroundStyle(.primary)
            Text("Free software under the GNU GPL 3.0 or later, with no warranty.")
            HStack(spacing: 16) {
                Link("Source Code", destination: Self.source)
                Button("Acknowledgements") { showAcknowledgements = true }
            }
            .buttonStyle(.borderless)
            if let expiry = BuildExpiry.date {
                Text("This build stops opening on \(expiry.formatted(date: .long, time: .omitted)). Update it in TestFlight before then.")
                    .foregroundStyle(BuildExpiry.isSoon ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .sheet(isPresented: $showAcknowledgements) { Acknowledgements() }
    }

    static let source = URL(string: "https://github.com/stephenmhoc/lantern")!

    static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "") (\(info?["CFBundleVersion"] as? String ?? ""))"
    }
}

/// The GNU GPL and the third-party notices, as bundled with the app (LICENSE and
/// THIRD_PARTY_NOTICES.md at the repository's root): readable offline.
struct Acknowledgements: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                NavigationLink("GNU General Public License") {
                    BundledText(file: "LICENSE").navigationTitle("License")
                }
                NavigationLink("Third-Party Notices") {
                    BundledText(file: "THIRD_PARTY_NOTICES.md").navigationTitle("Third-Party Notices")
                }
            }
            .navigationTitle("Acknowledgements")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { DoneButton { dismiss() } }
            }
        }
    }
}

/// A text file from the app's bundle, a paragraph per row so a long one scrolls smoothly.
private struct BundledText: View {
    let paragraphs: [String]

    init(file: String) {
        let url = Bundle.main.url(forResource: file, withExtension: nil)
        let text = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        paragraphs = text.components(separatedBy: "\n\n")
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(paragraphs.indices, id: \.self) { Text(verbatim: paragraphs[$0]) }
            }
            .font(.caption.monospaced())
            .textSelection(.enabled)
            .padding()
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings › General: the web search key, Personalization, reply stats, and whether the chats
/// sync. On the Mac, also which build this is (iPhone and iPad have it under the three parts).
struct GeneralSettingsView: View {
    @AppStorage(Engine.customPromptKey) private var customPrompt = ""
    @AppStorage(Engine.showStatsKey) private var showStats = false
    /// The stored Tavily key, masked; nil without one.
    @State private var maskedKey = WebSearcher.maskedKey
    /// A key being typed (no key yet, or Change Key…): saved on Save.
    @State private var newKey = ""
    @State private var changingKey = false
    @FocusState private var keyFocused: Bool
    /// Whether iCloud is signed in, for the chats' sync (nil until known).
    @State private var iCloud: Bool?

    var body: some View {
        Form {
            Section {
                if let maskedKey, !changingKey {
                    LabeledContent {
                        Menu {
                            Button("Change Key…", systemImage: "pencil") {
                                changingKey = true
                                keyFocused = true
                            }
                            Button("Remove Key", systemImage: "trash", role: .destructive) {
                                WebSearcher.setKey("")
                                self.maskedKey = nil
                            }
                        } label: {
                            Text(maskedKey)
                                .font(.body.monospaced())
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                        .menuStyle(.button)
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Tavily API key ending in \(maskedKey.suffix(4))")
                        .accessibilityHint("Change or remove the key")
                    } label: {
                        Label("Tavily API Key", systemImage: "key")
                    }
                } else {
                    HStack(spacing: 10) {
                        SecureField("Tavily API Key", text: $newKey, prompt: Text(verbatim: "tvly-…"))
                            .textContentType(.password)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .focused($keyFocused)
                            .submitLabel(.done)
                            .onSubmit(saveKey)
                        if changingKey {
                            Button("Cancel") {
                                changingKey = false
                                newKey = ""
                            }
                            .buttonStyle(.borderless)
                        }
                        Button("Save", action: saveKey)
                            .buttonStyle(.borderless)
                            .fontWeight(.semibold)
                            .disabled(newKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            } header: {
                Text("Web Search")
            } footer: {
                Text("With your own key from [tavily.com](https://tavily.com), a chat can look things up: turn on Search the Web in the chat's model menu. Searches go from this \(Device.name) straight to Tavily, and the key stays on it.")
            }

            Section {
                NavigationLink(value: SettingsPage.personalization) {
                    LabeledContent {
                        Text(customPrompt.isEmpty || Engine.customInstructions == nil ? "Default" : "Custom")
                    } label: {
                        Label("Personalization", systemImage: "person.text.rectangle")
                    }
                }
            } footer: {
                Text("Your instructions: what the model is told at the start of every new chat.")
            }

            Section {
                Toggle(isOn: $showStats) {
                    Label("Show Reply Stats", systemImage: "gauge.with.dots.needle.33percent")
                }
            } footer: {
                Text("Under each answer: the tokens it wrote, how fast, how long it took, and how much of the chat's context is used.")
            }

            Section {
                LabeledContent {
                    if let syncing { Text(syncing ? (syncProblem == nil ? "On" : "Not Working") : "Off") }
                } label: {
                    Label("iCloud Sync", systemImage: "icloud")
                }
            } footer: {
                VStack(spacing: 0) {
                    Text(syncing == false
                         ? "Chats stay on this \(Device.name). Sign in to iCloud to have them on your other devices too."
                         : syncProblem ?? "Your chats are on each of your devices signed in to the same iCloud account.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    #if targetEnvironment(macCatalyst)
                    SettingsAbout().padding(.top, 28)
                    #endif
                }
            }
        }
        .navigationTitle("General")
        .navigationBarTitleDisplayMode(.inline)
        .task { iCloud = await ChatStore.signedIn() }
    }

    /// Whether the chats sync: iCloud signed in, and a store that uses it. Nil until known.
    private var syncing: Bool? { iCloud.map { $0 && ChatStore.syncs } }

    /// Why the chats aren't syncing though iCloud is on (an upload or download that failed).
    private var syncProblem: String? { SyncStatus.shared.problem }

    private func saveKey() {
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        WebSearcher.setKey(key)
        maskedKey = WebSearcher.maskedKey
        newKey = ""
        changingKey = false
        keyFocused = false
    }
}

/// Settings › Connections. On iPhone and iPad: the paired Mac (or pairing with one) and how Lantern
/// reaches it, Tailscale included (`ComputersView`). On a Mac: what it serves and to whom, the
/// other Mac it uses, and Tailscale (`MacSections`).
struct ConnectionsView: View {
    var body: some View {
        #if targetEnvironment(macCatalyst)
        Form { MacSections() }
            .navigationTitle("Connections")
            .navigationBarTitleDisplayMode(.inline)
        #else
        ComputersView()
        #endif
    }
}

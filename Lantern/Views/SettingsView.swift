import SwiftUI

/// Pages pushed inside the Settings sheet.
enum SettingsPage: Hashable {
    case model
    case mac
    case personalization
    /// The Mac that serves: a code for a device to pair with (`PairDeviceView`).
    case pairDevice
}

/// Settings with its pages: a sheet on iPhone and iPad, a window of its own on the Mac.
struct SettingsStack: View {
    @Binding var path: [SettingsPage]

    var body: some View {
        NavigationStack(path: $path) {
            SettingsView()
                .navigationDestination(for: SettingsPage.self) { page in
                    switch page {
                    case .model: ModelsView()
                    case .mac: ComputersView()
                    case .personalization: PersonalizationView()
                    case .pairDevice:
                        #if targetEnvironment(macCatalyst)
                        PairDeviceView()
                        #else
                        EmptyView()
                        #endif
                    }
                }
        }
    }
}

/// Settings: the model that answers every chat, the Mac (on a Mac, what it runs and who it
/// serves), the web search key, the instructions, and which build this is.
struct SettingsView: View {
    @Environment(Engine.self) private var engine
    @Environment(ModelStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(Engine.customPromptKey) private var customPrompt = ""
    @AppStorage(Engine.showStatsKey) private var showStats = false
    @State private var selection = ModelSelection.shared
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
                NavigationLink(value: SettingsPage.model) {
                    LabeledContent {
                        Text(modelStatus).monospacedDigit()
                    } label: {
                        Label(selection.title, systemImage: symbol)
                    }
                }
                #if !targetEnvironment(macCatalyst)
                NavigationLink(value: SettingsPage.mac) {
                    LabeledContent {
                        Text(engine.mac.isConfigured ? engine.mac.computerName : "Not Paired")
                    } label: {
                        Label("Mac", systemImage: "desktopcomputer")
                    }
                }
                #endif
            } header: {
                Text("Model")
            } footer: {
                Text("The model you pick answers every chat on this \(Device.name).")
            }

            #if targetEnvironment(macCatalyst)
            MacSections()
            #endif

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
            } footer: {
                VStack(spacing: 4) {
                    if iCloud == false {
                        Text("Chats stay on this \(Device.name). Sign in to iCloud to have them on your other devices too.")
                            .padding(.bottom, 6)
                    }
                    Text("Lantern \(Self.version)")
                    if let expiry = BuildExpiry.date {
                        Text("This build stops opening on \(expiry.formatted(date: .long, time: .omitted)). Update it in TestFlight before then.")
                            .foregroundStyle(BuildExpiry.isSoon ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        #if !targetEnvironment(macCatalyst)  // a window of its own on the Mac
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        #endif
        .task { iCloud = await ChatStore.signedIn() }
    }

    private func saveKey() {
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        WebSearcher.setKey(key)
        maskedKey = WebSearcher.maskedKey
        newKey = ""
        changingKey = false
        keyFocused = false
    }

    private var symbol: String {
        switch selection.place {
        case .device: CatalogModel.deviceSymbol
        case .pairedMac: "desktopcomputer"
        case .thisMac: "laptopcomputer"
        }
    }

    /// "Ready", "Downloading 42%", "Loading", or what's wrong.
    private var modelStatus: String {
        if let link = selection.link {
            if link.loadingModel != nil { return "Loading" }
            if let problem = link.problem {
                if case .notDownloaded = problem { return "Not Downloaded" }
                if case .downloading(_, let p) = problem { return p.map { "Downloading \(Int($0 * 100))%" } ?? "Waiting" }
                return problem == .notPaired || problem == .unreachable ? "Not Reachable" : "Needs Attention"
            }
            return link.route.host == nil ? "" : "Ready"
        }
        switch store.state {
        case .ready: return "Ready"
        case .downloading(let p): return "Downloading \(Int(p * 100))%"
        case .paused: return "Paused"
        case .failed: return "Needs Attention"
        case .missing: return "Not Downloaded"
        }
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "") (\(info?["CFBundleVersion"] as? String ?? ""))"
    }
}

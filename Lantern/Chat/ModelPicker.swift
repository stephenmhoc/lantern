// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// The model that answers and how this chat uses it, at the top of the chat: its name, with a book
/// while it can look things up in your library. On iPhone the chat's title is over it. Opens
/// `ModelMenu`: a popover on iPad, a sheet on iPhone. (The Mac's is `MacModelItem`.)
struct ModelButton: View {
    @Bindable var conversation: Conversation
    /// The menu is a sheet, with a header of its own. (Inside a popover the size class is compact.)
    var isPhone = false
    /// iPhone: the chat's title, on the first line (nil in a new chat).
    var title: String?
    /// Around the menu: the keyboard goes down under the iPhone's sheet, and comes back.
    var willOpen: () -> Void = {}
    var didClose: () -> Void = {}
    @Environment(Engine.self) private var engine
    @State private var isOpen = false
    /// Where a row leads, once the menu has gone: a sheet can't open over one that's closing.
    @State private var next: OpenSheetAction?

    var body: some View {
        Button(action: open) { label }
        .modifier(BarCapsule(ownGlass: isPhone))
        // Not disabled while the chat answers: that would fade the chat's title too.
        .allowsHitTesting(!isAnswering)
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            ModelMenu(conversation: conversation, isSheet: isPhone) { action in
                next = action
                isOpen = false
            }
            .onDisappear {
                // Not both: the keyboard would come up and go again under Settings.
                if let next { next() } else { didClose() }
                next = nil
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title.map { "\($0). Model" } ?? "Model")
        .accessibilityValue(isAnswering ? look.spoken + ". Can't be changed while it answers" : look.spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
        .help("The model, thinking and search")
        #if DEBUG
        .task {
            guard DebugLaunch.ui == "picker" else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { isOpen = true }
        }
        #endif
    }

    private var isAnswering: Bool { engine.running == conversation.persistentModelID }

    private func open() {
        guard !isAnswering else { return }
        willOpen()
        isOpen = true
    }

    private var look: ModelLook { ModelLook(conversation, engine: engine) }

    @ViewBuilder private var label: some View {
        if let title {
            VStack(spacing: 1) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                model.font(.caption).foregroundStyle(Color.quietLabel)
            }
            .frame(maxWidth: 210)
            .padding(.horizontal, 6)
        } else {
            model.font(.subheadline.weight(.semibold))
        }
    }

    private var model: some View {
        HStack(spacing: 5) {
            if look.usesLibrary { Image(systemName: "book").imageScale(.small) }
            Text(look.name).lineLimit(1)
            if !isAnswering { Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(Color.quietLabel) }
        }
    }
}

/// The model button's capsule: glass on iOS 26 and later (the bar's own on iPad; in the middle of
/// iPhone's bar there's none), a grey fill before.
private struct BarCapsule: ViewModifier {
    let ownGlass: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            if ownGlass {
                content.buttonStyle(.glass).buttonBorderShape(.capsule).tint(.primary)
            } else {
                content.tint(.primary)
            }
        } else {
            content.buttonStyle(.bordered).buttonBorderShape(.capsule).tint(.primary)
        }
    }
}

/// What the model button says, on every platform.
struct ModelLook: Equatable {
    let name: String
    /// A book, while this chat can look things up in a library that's ready.
    let usesLibrary: Bool
    /// VoiceOver's: where it runs and what's on.
    let spoken: String

    init(_ conversation: Conversation, engine: Engine) {
        let selection = ModelSelection.shared
        name = selection.title
        if conversation.librarySearch, case .toggle(let library) = LibraryInfo.pickerRow(selection.link) {
            usesLibrary = library.state == .ready
        } else {
            usesLibrary = false
        }
        let place = switch selection.place {
        case .device: "this \(Device.name)"
        case .pairedMac: engine.mac.computerName
        case .thisMac: "this Mac"
        }
        var spoken = "\(selection.title), on \(place)"
        if conversation.thinking != .off { spoken += ", thinks first" }
        if conversation.webSearch, WebSearcher.hasKey { spoken += ", searches the web" }
        if usesLibrary { spoken += ", searches your library" }
        self.spoken = spoken
    }
}

#if targetEnvironment(macCatalyst)
/// The Mac's model button is an item of the window's toolbar (`MacTitleBar`): AppKit's toolbar
/// takes every click up there, so one drawn in the chat would never get any. This keeps the item
/// saying what `ModelButton` does, and opens the same menu from it.
struct MacModelItem: View {
    let conversation: Conversation
    /// Library or Kept is open in the chat's place: the menu's switches would be a chat's that isn't there.
    let isAway: Bool
    let bar: MacTitleBar
    @Environment(Engine.self) private var engine
    @Environment(\.showModel) private var showModel
    @Environment(\.showSettings) private var showSettings
    @Environment(\.showLibrary) private var showLibrary

    var body: some View {
        Color.clear
            .onChange(of: ModelLook(conversation, engine: engine), initial: true) { _, look in bar.show(look) }
            .onChange(of: isAway || engine.running == conversation.persistentModelID, initial: true) { _, off in bar.isDimmed = off }
            .onChange(of: conversation.persistentModelID, initial: true) {
                bar.modelMenu?.dismiss(animated: true)  // it's the last chat's
                bar.openModel = open
            }
            #if DEBUG
            .task {
                guard DebugLaunch.ui == "picker" else { return }
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { open() }
            }
            #endif
    }

    private func open() {
        // A click with the menu open closes it, as a Mac's pop-up does.
        if let menu = bar.modelMenu {
            if !menu.isBeingDismissed { menu.dismiss(animated: true) }
            return
        }
        // Nothing over a sheet (Compare, an alert), which has the window until it's done.
        guard let root = bar.scene?.keyWindow?.rootViewController ?? bar.scene?.windows.first?.rootViewController,
              root.presentedViewController == nil else { return }
        weak var shown: UIViewController?
        let menu = ModelMenu(conversation: conversation, isSheet: false) { action in
            shown?.dismiss(animated: true) { action?() }
        }
        let host = UIHostingController(rootView: menu.environment(engine).environment(engine.store)
            .environment(\.showModel, showModel).environment(\.showSettings, showSettings).environment(\.showLibrary, showLibrary))
        shown = host
        bar.modelMenu = host
        host.sizingOptions = .preferredContentSize
        host.modalPresentationStyle = .popover
        host.popoverPresentationController?.sourceItem = bar.modelItem
        root.present(host, animated: true)
    }
}
#endif

/// The model button's menu. The model that answers (picked in Settings › Models, for every chat:
/// its row leads there), then how this chat answers: Think First, Search the Web, and with a Mac's
/// model, Search Your Library.
struct ModelMenu: View {
    @Bindable var conversation: Conversation
    let isSheet: Bool
    /// Closes the menu, then goes there (Settings and its pages), if anywhere.
    let leave: (OpenSheetAction?) -> Void
    @Environment(Engine.self) private var engine
    @Environment(ModelStore.self) private var store
    @Environment(\.showModel) private var showModel
    @Environment(\.showSettings) private var showSettings
    @Environment(\.showLibrary) private var showLibrary
    @State private var selection = ModelSelection.shared
    @State private var height: CGFloat = 330
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 22

    var body: some View {
        VStack(spacing: 0) {
            if isSheet { header }
            ScrollView {
                rows
                    .padding(isSheet ? 16 : 12)
                    .padding(.top, isSheet ? -8 : 0)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: isSheet ? nil : 340, height: isSheet ? nil : min(height, 620))
        .background { if isSheet { Color(.systemGroupedBackground).ignoresSafeArea() } }
        .presentationDetents([.height(height + 60), .large])
        .presentationDragIndicator(.visible)
        .tint(Color(.switchOn))
        .toggleStyle(.switch)  // the Mac's checkbox reads as a form, not a setting of the chat
    }

    private var header: some View {
        ZStack {
            Text("Model").font(.headline).accessibilityAddTraits(.isHeader)
            HStack {
                Spacer()
                Button { leave(nil) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Color(.label))
                        .frame(width: 44, height: 44)
                        .background(Color(.tertiarySystemFill), in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
    }

    private var rows: some View {
        VStack(spacing: isSheet ? 14 : 10) {
            card {
                Button { leave(showModel) } label: {
                    row(symbol: symbol, title: selection.title, note: note) { chevron }
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens Settings to pick the model")
            }
            card {
                Toggle(isOn: thinking) { text("lightbulb", "Think First", "Slower, for hard questions") }
                    .modifier(RowPadding())
                Divider().padding(.leading, 16)
                if WebSearcher.hasKey {
                    Toggle(isOn: webSearch) { text("globe", "Search the Web", "When a question needs it") }
                        .modifier(RowPadding())
                } else {
                    // No key yet: the row leads to where it goes, rather than a switch that does nothing.
                    setUp("globe", "Search the Web", "Uses your own Tavily key", hint: "Opens Settings to add a Tavily API key", showSettings)
                }
                library
            }
        }
    }

    /// Search Your Library, in the library where the model runs. With one there, the chat's switch;
    /// on this device with none yet, a row to Settings › Library; for another Mac's model, nothing.
    @ViewBuilder private var library: some View {
        switch LibraryInfo.pickerRow(selection.link) {
        case .hidden:
            EmptyView()
        case .setUp:
            Divider().padding(.leading, 16)
            setUp("books.vertical", "Search Your Library", "Offline Wikipedia and more", hint: Device.isMac ? "Opens Settings to pick a folder of ZIM files" : "Opens Settings to download a library", showLibrary)
        case .toggle(let library):
            Divider().padding(.leading, 16)
            Toggle(isOn: librarySearch) { text("books.vertical", "Search Your Library", libraryNote(library)) }
                .modifier(RowPadding())
        }
    }

    private func libraryNote(_ library: LibraryInfo) -> String {
        let place = switch selection.place {
        case .device: "this \(Device.name)"
        case .thisMac: "this Mac"
        case .pairedMac: selection.link?.computerName ?? "your Mac"
        }
        return switch library.state {
        case .ready: "\(library.summary) on \(place)"
        case .starting: "Starting on \(place)"
        default: "Not working on \(place). See Settings › Library"
        }
    }

    // MARK: - Rows

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 0, content: content)
            .background(isSheet ? Color(.secondarySystemGroupedBackground) : Color(.quaternarySystemFill),
                        in: .rect(cornerRadius: isSheet ? 20 : 16, style: .continuous))
    }

    private struct RowPadding: ViewModifier {
        func body(content: Content) -> some View {
            content.padding(.horizontal, 16).padding(.vertical, Device.isMac ? 9 : 11)
        }
    }

    private func text(_ symbol: String, _ title: String, _ note: String) -> some View {
        HStack(spacing: 14) {
            // The words need all the width at the largest text sizes.
            if !typeSize.isAccessibilitySize {
                Image(systemName: symbol)
                    .font(.body)
                    .foregroundStyle(Color.quietLabel)
                    .frame(width: symbolWidth)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).foregroundStyle(Color(.label))
                Text(note).font(.footnote).foregroundStyle(Color.quietLabel)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(symbol: String, title: String, note: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 8) {
            text(symbol, title, note)
            trailing()
        }
        .modifier(RowPadding())
        .contentShape(.rect)
    }

    private func setUp(_ symbol: String, _ title: String, _ note: String, hint: String, _ action: OpenSheetAction) -> some View {
        Button { leave(action) } label: {
            row(symbol: symbol, title: title, note: note) {
                if !typeSize.isAccessibilitySize { Text("Set Up").font(.subheadline).foregroundStyle(Color.quietLabel) }
                chevron
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint(hint)
    }

    private var chevron: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.quietLabel)
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch selection.place {
        case .device: CatalogModel.deviceSymbol
        case .pairedMac: "desktopcomputer"
        case .thisMac: "laptopcomputer"
        }
    }

    /// Where it runs, or why it can't answer yet.
    private var note: String {
        if let link = selection.link {
            if let loading = link.loadingText { return loading }
            if let problem = link.problem { return problem.title }
            return "On \(selection.place == .thisMac ? "this Mac" : link.computerName), answers every chat"
        }
        switch store.state {
        case .ready: return "On this \(Device.name), answers every chat"
        case .downloading(let p): return "Downloading \(Int(p * 100))%"
        default: return "Not downloaded yet"
        }
    }

    // MARK: - The chat's settings, remembered for new chats

    private var thinking: Binding<Bool> {
        Binding(get: { conversation.thinking != .off }, set: { on in
            conversation.thinking = on ? .high : .off
            ChatDefaults.remember(conversation)
        })
    }

    private var webSearch: Binding<Bool> {
        Binding(get: { conversation.webSearch }, set: { on in
            conversation.webSearch = on
            ChatDefaults.remember(conversation)
            engine.prepare(conversation)  // the system turn changed: read it while the question is typed
        })
    }

    private var librarySearch: Binding<Bool> {
        Binding(get: { conversation.librarySearch }, set: { on in
            conversation.librarySearch = on
            ChatDefaults.remember(conversation)
            engine.prepare(conversation)  // a Gemma's system turn changed, as with the web
        })
    }
}

/// A model's place as a symbol: this device, a Mac.
struct ModelSymbol: View {
    let place: ModelPlace

    var body: some View {
        Image(systemName: place == .device ? CatalogModel.deviceSymbol : place == .thisMac ? "laptopcomputer" : "desktopcomputer")
            .foregroundStyle(Color(.secondaryLabel))
            .font(.title3)
            .frame(width: 30)
            .accessibilityHidden(true)
    }
}

/// Compare With: which model writes the second answer, and whether it thinks. Any model that can
/// answer now: a downloaded Gemma, a Mac's running model. The switch starts as the first answer
/// was made; the first answer's own model can be picked once it's flipped.
struct ComparePicker: View {
    struct Row: Identifiable {
        let choice: ModelSelection.Choice
        var title: String
        var place: ModelPlace
        var note: String
        var enabled: Bool
        var id: String { choice.raw }
    }

    /// Whether the answer being compared was written with thinking.
    let answerThought: Bool
    let rows: (_ thinking: Bool) -> [Row]
    let select: (ModelSelection.Choice, _ thinking: Bool) -> Void
    let close: () -> Void
    @State private var thinking: Bool

    init(answerThought: Bool, rows: @escaping (_ thinking: Bool) -> [Row],
         select: @escaping (ModelSelection.Choice, _ thinking: Bool) -> Void, close: @escaping () -> Void) {
        self.answerThought = answerThought
        self.rows = rows
        self.select = select
        self.close = close
        _thinking = State(initialValue: answerThought)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    let shown = rows(thinking)
                    ForEach(shown) { row($0) }
                    if shown.isEmpty {
                        Text("No other model can answer right now.").foregroundStyle(.secondary)
                    }
                }
                Section {
                    Toggle(isOn: $thinking) { Label("Think First", systemImage: "lightbulb") }
                } footer: {
                    Text("""
                        For the second answer. This one was written with thinking \(answerThought ? "on" : "off"): \
                        switch it to compare the same model \(answerThought ? "without" : "with") it.
                        """)
                }
            }
            .toggleStyle(.switch)
            .scrollContentBackground(.hidden)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Compare With")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close) }
            }
        }
    }

    private func row(_ row: Row) -> some View {
        Button { select(row.choice, thinking) } label: {
            HStack(spacing: 12) {
                ModelSymbol(place: row.place)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title).foregroundStyle(Color(.label))
                    Text(row.note).font(.footnote).foregroundStyle(Color(.secondaryLabel))
                }
                Spacer(minLength: 8)
            }
            .contentShape(.rect)
        }
        .disabled(!row.enabled)
        .opacity(row.enabled ? 1 : 0.45)
    }
}

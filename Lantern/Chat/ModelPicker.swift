// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// The composer's model button opens this: a sheet on iPhone (half height, pulls up to full), a
/// popover on iPad and the Mac. The model that answers (picked in Settings › Models, for every
/// chat: its row leads there), then how this chat answers: Think First, Search the Web, and with a
/// Mac's model, Search Your Library.
struct ModelPicker: View {
    /// Opens Settings › Models.
    let openModels: () -> Void
    let thinking: Binding<Bool>
    var search: Binding<Bool>?
    /// Opens Settings, where the Tavily key goes.
    var setUpSearch: (() -> Void)?
    /// The chat's Search Your Library.
    var library: Binding<Bool>?
    /// Opens Settings › Library (this Mac, with no folder yet).
    var setUpLibrary: (() -> Void)?
    let close: () -> Void
    @Environment(Engine.self) private var engine
    @Environment(ModelStore.self) private var store
    @State private var selection = ModelSelection.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(action: openModels) {
                        HStack(spacing: 12) {
                            ModelSymbol(place: selection.place)
                            VStack(alignment: .leading, spacing: 2) {
                                // Explicit colours: in a list button, `.primary` and `.secondary` take the amber tint.
                                Text(selection.title).foregroundStyle(Color(.label))
                                Text(note).font(.footnote).foregroundStyle(Color(.secondaryLabel))
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color(.tertiaryLabel))
                                .accessibilityHidden(true)
                        }
                        .contentShape(.rect)
                    }
                    .accessibilityHint("Opens Settings to pick the model")
                } footer: {
                    Text("Answers every chat. Pick another in Settings.")
                }
                Section {
                    Toggle(isOn: thinking) { Label("Think First", systemImage: "lightbulb") }
                } footer: {
                    Text("The model reasons before it answers: slower, but better at hard questions.")
                }
                if let search {
                    Section {
                        if WebSearcher.hasKey {
                            Toggle(isOn: search) { Label("Search the Web", systemImage: "globe") }
                        } else {
                            // No key yet: the row leads to where it goes, rather than a switch that does nothing.
                            Button { setUpSearch?() } label: {
                                LabeledContent {
                                    HStack(spacing: 4) {
                                        Text("Set Up")
                                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                                    }
                                    .foregroundStyle(Color(.secondaryLabel))
                                } label: {
                                    Label { Text("Search the Web").foregroundStyle(Color(.label)) } icon: { Image(systemName: "globe") }
                                }
                            }
                            .accessibilityHint("Opens Settings to add a Tavily API key")
                        }
                    } footer: {
                        Text(WebSearcher.hasKey
                             ? "The model looks things up when a question needs it, and shows its sources."
                             : "Searching uses your own Tavily API key. Add it in Settings.")
                    }
                }
                if let library { librarySection(library) }
            }
            .toggleStyle(.switch)  // the Mac's checkbox reads as a form, not a setting of the chat
            .scrollContentBackground(.hidden)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { DoneButton(action: close) }
            }
        }
    }

    /// Search Your Library: only for a Mac's model that takes tools. With a library there, the
    /// chat's switch; on this Mac with none yet, a row to Settings › Library; else nothing (an
    /// iPhone never sets one up).
    @ViewBuilder private func librarySection(_ on: Binding<Bool>) -> some View {
        switch LibraryInfo.pickerRow(selection.link) {
        case .hidden:
            EmptyView()
        case .setUp:
            Section {
                Button { setUpLibrary?() } label: {
                    LabeledContent {
                        HStack(spacing: 4) {
                            Text("Set Up")
                            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                        }
                        .foregroundStyle(Color(.secondaryLabel))
                    } label: {
                        Label { Text("Search Your Library").foregroundStyle(Color(.label)) } icon: { Image(systemName: "books.vertical") }
                    }
                }
                .accessibilityHint("Opens Settings to pick a folder of ZIM files")
            } footer: {
                Text("Pick a folder of offline Wikipedia, Stack Overflow and more, and the model looks things up in it.")
            }
        case .toggle(let library):
            Section {
                Toggle(isOn: on) { Label("Search Your Library", systemImage: "books.vertical") }
            } footer: {
                Text(libraryFooter(library))
            }
        }
    }

    private func libraryFooter(_ library: LibraryInfo) -> String {
        let place = selection.place == .thisMac ? "this Mac" : selection.link?.computerName ?? "your Mac"
        switch library.state {
        case .ready:
            return "The model looks things up in the library on \(place) (\(library.summary)) when a question needs it."
        case .starting:
            return "The library on \(place) is starting. The model looks things up in it once it's ready."
        default:
            return "The library on \(place) isn't working. \(selection.place == .thisMac ? "See" : "Check it on that Mac, in") Settings › Library."
        }
    }

    /// Where it runs, or why it can't answer yet.
    private var note: String {
        if let link = selection.link {
            if let loading = link.loadingText { return loading }
            if let problem = link.problem { return problem.title }
            return selection.place == .thisMac ? "On this Mac" : "On \(link.computerName)"
        }
        switch store.state {
        case .ready: return "On this \(Device.name)"
        case .downloading(let p): return "Downloading · \(Int(p * 100))%"
        default: return "Not downloaded yet"
        }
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

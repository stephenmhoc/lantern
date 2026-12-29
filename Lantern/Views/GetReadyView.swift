// SPDX-License-Identifier: GPL-3.0-or-later

#if !targetEnvironment(macCatalyst)
import SwiftUI

/// The sidebar's Get Ready: three questions, then what's here, what's arriving and what only you can do.
struct GetReadyView: View {
    let open: (LibraryStep) -> Void
    @State private var ready = Readiness.shared
    /// The questions again, over what was chosen.
    @State private var changing = false

    var body: some View {
        if let answers = ready.answers, !changing {
            ReadyList(answers: answers, open: open) { changing = true }
        } else {
            ReadyQuestions(answers: ready.answers ?? .init(), cancel: changing ? { changing = false } : nil) { new in
                ready.start(new)
                withAnimation { changing = false }
            }
        }
    }
}

/// The sidebar's row. On its own, so a download's progress redraws only this.
struct GetReadyLabel: View {
    @State private var ready = Readiness.shared

    var body: some View {
        Label("Get Ready", systemImage: "checkmark.shield").badge(badge)
    }

    private var badge: Text? {
        switch ready.overall {
        case nil: nil
        case .ready: Text(ready.test == nil ? "Try It" : "Ready")
        case .arriving(let done, _): Text(done, format: .percent.precision(.fractionLength(0)))
        case .stopped: Text("Needs You")
        }
    }
}

// MARK: - The questions

private struct ReadyQuestions: View {
    @State var answers: Readiness.Answers
    var cancel: (() -> Void)?
    let start: (Readiness.Answers) -> Void
    @State private var ready = Readiness.shared
    @State private var free = ModelStore.freeBytes
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                Text("Three questions. Lantern does the rest.").foregroundStyle(Color.quietLabel)
                question(1, "Who's at home?") { chips(Readiness.Home.allCases, \.title, $answers.home) }
                question(2, "What happens where you live?") { chips(Readiness.Hazard.allCases, \.title, $answers.hazards) }
                question(3, "How much room can it use?") {
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
                    layout { ForEach(ready.rooms, id: \.self) { room($0) } }
                    Text(holds).font(.footnote).foregroundStyle(Color.quietLabel)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .frame(maxWidth: 680, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                Button { start(answers) } label: {
                    Text(ready.isHere(answers.room) ? "Done" : "Get Ready")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 30).modifier(ProminentLabel())
                }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                .disabled(!ready.fits(answers.room, free: free))
                Text(note).font(.footnote).foregroundStyle(Color.quietLabel).multilineTextAlignment(.center)
                if let cancel { Button("Cancel", action: cancel).frame(minHeight: 44) }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .onAppear {
            free = ModelStore.freeBytes
            // The most of what was suggested that fits.
            if !ready.rooms.contains(answers.room) || ready.answers == nil && !ready.fits(answers.room, free: free) { answers.room = .essentials }
        }
        // Back from making room in the system's Settings.
        .onChange(of: phase) { if phase == .active { free = ModelStore.freeBytes } }
        .task { await LibraryStore.shared.checkForUpdates() }
    }

    private func question(_ number: Int, _ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "\(number).circle.fill").font(.title3).accessibilityHidden(true)
                Text(title).font(.headline)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func chips<T: Hashable>(_ all: [T], _ title: KeyPath<T, String>, _ chosen: Binding<Set<T>>) -> some View {
        Flow(spacing: 8) {
            ForEach(all, id: \.self) { item in
                let on = chosen.wrappedValue.contains(item)
                Button { chosen.wrappedValue.formSymmetricDifference([item]) } label: {
                    Text(item[keyPath: title])
                        .font(.callout.weight(.medium))  // the same either way, so a tap moves nothing
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .frame(minHeight: 44)
                        .modifier(Choice(on: on, shape: .capsule))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .sensoryFeedback(.selection, trigger: chosen.wrappedValue)
    }

    private func room(_ room: Readiness.Room) -> some View {
        let on = answers.room == room, fits = ready.fits(room, free: free)
        return Button { answers.room = room } label: {
            VStack(spacing: 4) {
                Text(room.title).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                Text(fits ? LibraryInfo.size(ready.size(room)) : "Needs \(LibraryInfo.size(ready.short(room, free: free))) more")
                    .font(.footnote).foregroundStyle(Color.quietLabel).multilineTextAlignment(.center)
            }
            .padding(8)
            .frame(maxWidth: .infinity, minHeight: 72)
            .modifier(Choice(on: on && fits, shape: .rect(cornerRadius: 18)))
        }
        .buttonStyle(.plain)
        .disabled(!fits)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var note: String {
        let dropped = ready.dropped(by: answers.room), names = dropped.models.map(\.name) + dropped.packs.map(\.title)
        if !names.isEmpty { return "Stops downloading \(names.formatted(.list(type: .and)))." }
        if ready.isHere(answers.room) { return "It's all on this \(Device.name) already." }
        let cellular = ready.mayUseCellular(answers.room)
        return cellular.isEmpty ? "Downloads on Wi‑Fi, and carries on if you leave Lantern."
            : "\(cellular.formatted(.list(type: .and))) may use cellular data, as started in Settings. The rest downloads on Wi‑Fi."
    }

    /// "Gemma 4 E4B, WikiMed and NHS Medicines A to Z. This iPhone has 41 GB free."
    private var holds: String {
        let names = ready.parts(answers.room).flatMap { part in part.model.map { [$0.name] } ?? part.packs.map(\.title) }
        return "\(names.formatted(.list(type: .and))). This \(Device.name) has \(LibraryInfo.size(free)) free."
    }
}

/// Something picked, or not: amber is yours.
private struct Choice<S: InsettableShape>: ViewModifier {
    let on: Bool
    let shape: S

    func body(content: Content) -> some View {
        content
            .background(on ? AnyShapeStyle(Color(uiColor: .userBubble)) : AnyShapeStyle(Color.card), in: shape)
            .overlay { if on { shape.strokeBorder(.tint, lineWidth: 1.5) } }
            .contentShape(shape)
    }
}

/// Leading rows that wrap.
private struct Flow: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let places = place(subviews, width: width)
        let used = zip(places, subviews).map { $0.x + min($1.sizeThatFits(.unspecified).width, width) }.max() ?? 0
        return CGSize(width: proposal.width ?? used, height: places.last.map { $0.y + ($0.height) } ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (place, view) in zip(place(subviews, width: bounds.width), subviews) {
            view.place(at: CGPoint(x: bounds.minX + place.x, y: bounds.minY + place.y), proposal: .init(width: bounds.width, height: nil))
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> [(x: CGFloat, y: CGFloat, height: CGFloat)] {
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(.init(width: width, height: nil))
            if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            defer { x += size.width + spacing }
            row = max(row, size.height)
            return (x, y, row)
        }
    }
}

// MARK: - What's here

private struct ReadyList: View {
    let answers: Readiness.Answers
    let open: (LibraryStep) -> Void
    let change: () -> Void
    @State private var ready = Readiness.shared

    var body: some View {
        let reading = ready.reading(answers)
        List {
            Section {
                ForEach(ready.parts(answers.room)) { part in PartRow(part: part) }
            } header: {
                VStack(alignment: .leading, spacing: 22) {
                    ReadySummary()
                    Text("On This \(Device.name)")
                }
                .padding(.bottom, 2)
            } footer: {
                Text("Pause or remove downloads in Settings, under Models and Library.")
            }
            Section("Only You Can Do This") {
                Button { open(.offlineTest) } label: {
                    row("Try It Offline", ready.test.map { "\(ready.answering?.name ?? "Gemma") answered with no connection on \($0.date.formatted(.dateTime.month(.abbreviated).day()))" }
                        ?? "Airplane Mode on, then ask one question", symbol: "wifi.slash", lit: ready.test != nil) {
                        if ready.test != nil { ReadyCheck() }
                        Chevron()
                    }
                }
            }
            if !reading.isEmpty {
                Section {
                    ForEach(reading, id: \.id) { article in
                        Button { open(.article(article, from: SidebarPage.ready.title)) } label: {
                            HStack {
                                Text(article.title).foregroundStyle(Color(.label))
                                Spacer(minLength: 0)
                                Chevron()
                            }
                            .contentShape(.rect)
                        }
                    }
                } header: {
                    Text("Read These First")
                } footer: {
                    Text("Picked for your answers. Keep the ones you'd want in a hurry with the bookmark.")
                }
            }
            Section { Button("Change Answers", action: change) }
        }
    }
}

/// Where it all stands, in a sentence. On its own, so a download's progress redraws only this.
private struct ReadySummary: View {
    @State private var ready = Readiness.shared

    var body: some View {
        Text(summary).font(.body).foregroundStyle(Color.quietLabel).textCase(nil)
    }

    private var summary: String {
        switch ready.overall {
        case .ready? where ready.macAnswers:
            "Your Mac answers your chats now. If it's out of reach, pick \(ready.answering?.name ?? "Gemma") with the button at the top of a chat."
        case .ready?, nil:
            ready.test == nil ? "Everything is on this \(Device.name). One thing left: try it with no connection."
                : "This \(Device.name) can answer with no connection."
        case .arriving(let done, let note)?:
            note != nil ? "Waiting for Wi‑Fi. It carries on by itself."
                : "\(done.formatted(.percent.precision(.fractionLength(0)))) here. You can leave Lantern while it downloads."
        case .stopped?: "Something needs you before this \(Device.name) is ready."
        }
    }
}

private struct PartRow: View {
    let part: Readiness.Part
    @State private var ready = Readiness.shared

    var body: some View {
        let progress = ready.progress(part)
        row(part.title, line(progress), symbol: part.symbol, lit: progress == .ready) {
            switch progress {
            case .ready: ReadyCheck()
            case .arriving(let done, _):
                ProgressView(value: done).progressViewStyle(Ring()).accessibilityLabel("Downloaded")
            case .stopped(_, let fix):
                CapsuleButton(fix) { ready.get(part) }
            }
        }
    }

    private func line(_ progress: Readiness.Progress) -> String {
        switch progress {
        case .ready: part.names
        case .arriving(_, let note?): note
        case .arriving(let done, _):
            "\(LibraryInfo.size(Int64(done * Double(ready.bytes(part))))) of \(LibraryInfo.size(ready.bytes(part)))"
        case .stopped(let why, _): why
        }
    }
}

private func row(_ title: String, _ detail: String, symbol: String, lit: Bool, @ViewBuilder trailing: () -> some View) -> some View {
    HStack(spacing: 12) {
        ShelfIcon(symbol: symbol, lit: lit)
        VStack(alignment: .leading, spacing: 2) {
            Text(title).foregroundStyle(Color(.label))
            Text(detail).font(.footnote).foregroundStyle(Color.quietLabel).monospacedDigit()
        }
        Spacer(minLength: 0)
        trailing()
    }
    .frame(minHeight: 44)
    .contentShape(.rect)
    .accessibilityElement(children: .combine)
}

private struct ReadyCheck: View {
    var body: some View {
        Image(systemName: "checkmark.circle.fill").font(.title2).symbolRenderingMode(.palette)
            .foregroundStyle(.black, .tint).accessibilityLabel("Ready")
    }
}

/// A download's progress as a ring, as the App Store's.
private struct Ring: ProgressViewStyle {
    @ScaledMetric(relativeTo: .title2) private var size: CGFloat = 24

    func makeBody(configuration: Configuration) -> some View {
        Circle().stroke(Color(.tertiarySystemFill), lineWidth: 3)
            .overlay {
                Circle().trim(from: 0, to: configuration.fractionCompleted ?? 0)
                    .stroke(.tint, style: .init(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
            }
            .frame(width: size, height: size)
    }
}

// MARK: - Trying it

/// Try It Offline: with every connection off, one real question to the model on this device.
struct OfflineTestView: View {
    /// Asks it in a new chat, which it opens.
    let ask: (String) -> Void
    @State private var ready = Readiness.shared
    @State private var selection = ModelSelection.shared
    @State private var models = ModelStore.shared
    @Environment(Engine.self) private var engine

    static let question = "How do I treat a burn?"

    var body: some View {
        List {
            Section {
                step("Turn on Airplane Mode", ready.isOffline ? "No connection. Good." : "In Control Center. If Wi‑Fi stays on, turn that off too.",
                     done: ready.isOffline)
            } header: {
                Text("The only way to be sure is to try. It takes a minute.")
                    .font(.body).foregroundStyle(Color.quietLabel).textCase(nil).padding(.bottom, 6)
            }
            Section {
                if !models.isReady {
                    step("Ask a question", "\(models.model.name) isn't on this \(Device.name) yet.", done: false)
                } else if selection.mode == .mac {
                    step("Ask a question", "Your Mac answers your chats now, and it may be out of reach in an outage.", done: false)
                    Button("Answer on This \(Device.name) Instead") { selection.select(.device(models.model.id)) }
                } else {
                    step("Ask a question", "“\(Self.question)” Lantern \(LibraryStore.shared.isReady ? "looks it up and " : "")answers here.", done: false)
                    Button("Ask It Now") { ask(Self.question) }
                        .disabled(!ready.isOffline || engine.isBusy)
                }
            } footer: {
                if let test = ready.test {
                    Text("\(ready.answering?.name ?? "Gemma") last answered with no connection on \(test.date.formatted(date: .abbreviated, time: .shortened)).")
                }
            }
        }
    }

    private func step(_ title: String, _ detail: String, done: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(Color.quietLabel)
            }
            Spacer(minLength: 0)
            if done { ReadyCheck() }
        }
        .accessibilityElement(children: .combine)
    }
}
#endif

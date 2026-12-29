// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftData
import SwiftUI

/// Shown in an empty chat, the page Lantern opens on: the flame and "Ask anything", then what this
/// device can look up (`LibraryShelf`) and what was last kept (`KeptItem`), lit from below by the
/// glow behind the message box. With neither it's only the flame. It's the transcript's background
/// view, so all of it goes with the first message.
struct EmptyChat: View {
    /// The page's place in the chat, set by the chat as it lays out.
    @Observable final class Room {
        /// How much of the page the keyboard covers.
        var keyboard: CGFloat = 0
        /// The message box over the bottom of it.
        var composer: CGFloat = 72
        /// The chat has no messages. With any, nothing here is worked out as it streams and saves.
        var isShown = false
    }

    let room: Room
    let open: (HomeDestination) -> Void

    var body: some View {
        if room.isShown { HomePage(room: room, open: open) }
    }
}

private struct HomePage: View {
    let room: EmptyChat.Room
    let open: (HomeDestination) -> Void
    @Environment(Engine.self) private var engine
    @Query(filter: #Predicate<Conversation> { $0.pinned }) private var chats: [Conversation]
    @State private var articles = KeptArticles.shared
    @State private var width: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var flame: CGFloat = 84
    @ScaledMetric(relativeTo: .subheadline) private var tile: CGFloat = 36

    private var isWide: Bool { width >= 600 }

    var body: some View {
        let shelves = Array(LibraryShelf.all(engine).prefix(LibraryShelf.most))
        let kept = KeptItem.all(in: chats, articles: articles.list)
        let alone = shelves.isEmpty && kept.isEmpty
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 0) {
                    hero(small: !alone)
                    // The keyboard is for asking: only the flame stays over it, unless all fits.
                    if !alone, room.keyboard < 100 || geo.size.height > 560 {
                        VStack(alignment: .leading, spacing: 0) {
                            if !shelves.isEmpty { shelfGrid(shelves) }
                            if !kept.isEmpty { keptList(kept) }
                        }
                        .frame(maxWidth: isWide ? 720 : 520)
                        .padding(.top, 26)
                        .transition(.opacity)
                    }
                }
                .padding(.horizontal, Chrome.sideInset)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // The message box covers the bottom of this view: centre in what's left above it.
        .padding(.bottom, room.composer)
        .background { LampGlow().ignoresSafeArea() }
        // With the keyboard up, the light rises from the message box on top of it.
        .padding(.bottom, room.keyboard)
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private func hero(small: Bool) -> some View {
        VStack(spacing: small ? 10 : 18) {
            Image(systemName: "flame.fill")
                .font(.system(size: min(small ? flame * 0.6 : flame, small ? 80 : 130)))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Ask anything")
                .font(small ? .title.bold() : .largeTitle.bold())
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
        }
    }

    // MARK: - Shelves

    @ViewBuilder private func shelfGrid(_ shelves: [LibraryShelf]) -> some View {
        heading(Text("Look something up"))
        let columns = typeSize.isAccessibilitySize ? 1 : isWide ? min(shelves.count, 4) : 2
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: columns), spacing: 10) {
            ForEach(shelves) { shelf in
                Button { open(.shelf(shelf)) } label: { card(shelf) }
                    .buttonStyle(CardButtonStyle())
                    .accessibilityLabel("\(shelf.title), \(shelf.source)")
            }
        }
    }

    private func card(_ shelf: LibraryShelf) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ShelfIcon(symbol: shelf.symbol, size: tile)
                VStack(alignment: .leading, spacing: 1) {
                    Text(shelf.title).font(.subheadline.weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1).minimumScaleFactor(0.8)
                    Text(shelf.source).font(.caption).foregroundStyle(Color.quietLabel).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if isWide, !shelf.hint.isEmpty {
                Text(shelf.hint).font(.footnote).foregroundStyle(Color.quietLabel)
                    .lineLimit(2, reservesSpace: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 64, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Kept

    @ViewBuilder private func keptList(_ kept: [KeptItem]) -> some View {
        let shown = Array(kept.prefix(isWide ? 3 : 2))
        HStack(alignment: .firstTextBaseline) {
            heading(Text("Kept"))
            Spacer()
            if kept.count > shown.count {
                Button("See All") { open(.allKept) }
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 14)
                    .contentShape(.rect)
                    .padding(.vertical, -14)
            }
        }
        .padding(.top, 22)
        VStack(spacing: 0) {
            ForEach(shown) { item in
                Button { open(.kept(item)) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.isArticle ? "book" : "bookmark.fill").foregroundStyle(.tint).frame(width: 20)
                        Text(item.title).font(.callout).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .frame(minHeight: 46)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("\(item.title), \(item.detail)")
                if item != shown.last { Divider().padding(.leading, 46) }
            }
        }
        .background(Color.card, in: .rect(cornerRadius: 20, style: .continuous))
    }

    private func heading(_ text: Text) -> some View {
        text.font(.footnote.weight(.semibold)).foregroundStyle(Color.quietLabel)
            .padding(.leading, 6)
            .padding(.bottom, 8)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A shelf's symbol, black on an amber square, as an answer's sources have.
struct ShelfIcon: View {
    let symbol: String
    var size: CGFloat = 32
    /// Grey for what isn't here yet.
    var lit = true

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(lit ? .black : .secondary)
            .frame(width: size, height: size)
            .background(lit ? Color(uiColor: GlowView.amber) : Color(.tertiarySystemFill), in: .rect(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A neutral card that darkens while it's pressed.
private struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color(.tertiarySystemFill) : .card, in: .rect(cornerRadius: 20, style: .continuous))
            .contentShape(.rect(cornerRadius: 20, style: .continuous))
            .hoverEffect(.highlight)
    }
}

/// The lamp's light: amber from the bottom edge, gone by the middle of the page.
private struct LampGlow: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let width = min(max(geo.size.width * 1.35, 860), 1500)
            let height = min(geo.size.height * 1.05, 860)
            EllipticalGradient(stops: stops, center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5)
                .frame(width: width, height: height)
                .position(x: geo.size.width / 2, y: geo.size.height - 40)
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var stops: [Gradient.Stop] {
        colorScheme == .dark
            ? [.init(color: Color(red: 1, green: 0.63, blue: 0.2, opacity: 0.4), location: 0),
               .init(color: Color(red: 1, green: 0.55, blue: 0.16, opacity: 0.13), location: 0.5),
               .init(color: Color(red: 1, green: 0.55, blue: 0.16, opacity: 0), location: 1)]
            : [.init(color: Color(red: 1, green: 0.75, blue: 0.35, opacity: 0.55), location: 0),
               .init(color: Color(red: 1, green: 0.8, blue: 0.51, opacity: 0.2), location: 0.52),
               .init(color: Color(red: 1, green: 0.84, blue: 0.59, opacity: 0), location: 1)]
    }
}

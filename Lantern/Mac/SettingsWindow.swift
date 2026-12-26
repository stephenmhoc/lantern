// SPDX-License-Identifier: GPL-3.0-or-later

#if targetEnvironment(macCatalyst)
import SwiftUI
import UIKit

/// Settings on the Mac: a window of its own (⌘, or the app menu), not a sheet over the chat, and
/// one only: showing it again brings it forward, on the page asked for. Its parts, General, Models
/// and Connections, are tabs in the title bar's toolbar, as a Mac app's settings have them (a
/// preference-style `NSToolbar` with selectable items); each tab is a navigation stack of its own
/// for the pages pushed inside it. (The Mac build allows more than one scene for it: the post-build
/// script in project.yml.)
@Observable
final class SettingsWindow {
    static let shared = SettingsWindow()
    static let id = "settings"
    static let size = CGSize(width: 600, height: 660)

    /// The tab showing: one of `SettingsPage.parts`.
    var tab = SettingsPage.general {
        didSet {
            scene?.title = tab.title
            tabs?.select(tab)
        }
    }
    /// Each tab's pushed pages.
    var paths: [SettingsPage: [SettingsPage]] = [:]
    /// The window's scene while it's open.
    @ObservationIgnored weak var scene: UIWindowScene?
    @ObservationIgnored private var tabs: SettingsTabs?

    func show(_ page: SettingsPage?, open: OpenWindowAction) {
        if let page {
            tab = page.part
            paths[page.part] = page == page.part ? [] : [page]
        }
        if let scene, scene.activationState != .unattached {
            UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: scene.session))
        } else {
            open(id: Self.id)
        }
    }

    fileprivate func attach(_ scene: UIWindowScene) {
        guard self.scene !== scene else { return }
        self.scene = scene
        scene.title = tab.title
        scene.sizeRestrictions?.minimumSize = Self.size
        scene.sizeRestrictions?.maximumSize = Self.size
        scene.sizeRestrictions?.allowsFullScreen = false
        let tabs = SettingsTabs { [weak self] in self?.tab = $0 }
        tabs.select(tab)
        self.tabs = tabs
        scene.titlebar?.toolbar = tabs.toolbar
        scene.titlebar?.toolbarStyle = .preference
        scene.titlebar?.titleVisibility = .visible
        scene.titlebar?.separatorStyle = .line  // and `HeaderBand` behind it
    }
}

/// The settings window's toolbar: a selectable item for each of Settings' parts, its symbol
/// over its name.
private final class SettingsTabs: NSObject, NSToolbarDelegate {
    let toolbar = NSToolbar(identifier: "settings.tabs")
    private let picked: (SettingsPage) -> Void

    init(picked: @escaping (SettingsPage) -> Void) {
        self.picked = picked
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
    }

    func select(_ tab: SettingsPage) {
        toolbar.selectedItemIdentifier = Self.identifier(tab)
    }

    private static func identifier(_ tab: SettingsPage) -> NSToolbarItem.Identifier {
        NSToolbarItem.Identifier("settings.\(tab.title)")
    }

    private var identifiers: [NSToolbarItem.Identifier] { SettingsPage.parts.map(Self.identifier) }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = SettingsPage.parts.first(where: { Self.identifier($0) == identifier }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = tab.title
        item.toolTip = tab.title
        item.image = UIImage(systemName: tab.symbol)
        item.target = self
        item.action = #selector(pick(_:))
        return item
    }

    @objc private func pick(_ item: NSToolbarItem) {
        guard let tab = SettingsPage.parts.first(where: { Self.identifier($0) == item.itemIdentifier }) else { return }
        picked(tab)
    }
}

struct SettingsWindowView: View {
    @State private var window = SettingsWindow.shared

    var body: some View {
        let tab = window.tab
        let path = Binding(get: { window.paths[tab] ?? [] }, set: { window.paths[tab] = $0 })
        NavigationStack(path: path) {
            tab.view
                .contentMargins(.top, 18, for: .scrollContent)  // clear of the header's rule
                .toolbar(.hidden, for: .navigationBar)  // the tab names it, in the window's title
                .navigationDestination(for: SettingsPage.self) { page in
                    // A pushed page: our own header row, back button and title, spaced clear of
                    // the rule (the system bar sat flush against it).
                    page.view
                        .toolbar(.hidden, for: .navigationBar)
                        .contentMargins(.top, 8, for: .scrollContent)
                        .safeAreaInset(edge: .top, spacing: 0) {
                            PushedHeader(title: page.title, back: tab.title) {
                                if !path.wrappedValue.isEmpty { path.wrappedValue.removeLast() }
                            } buttons: {}
                        }
                }
        }
        .id(tab)  // a stack of its own per tab
        .overlay(alignment: .top) { HeaderBand() }
        .background(SceneReader { window.attach($0) })
    }
}

/// A pushed page's header: "‹ General" (or the tab it's in) on the left, the page's title in the
/// middle, with room above it under the window's rule.
struct PushedHeader<Buttons: View>: View {
    let title: String
    let back: String
    let action: () -> Void
    /// At the right.
    @ViewBuilder var buttons: () -> Buttons

    var body: some View {
        ZStack {
            Text(title).font(.headline)
            HStack {
                Button(action: action) {
                    Label(back, systemImage: "chevron.left").labelStyle(.titleAndIcon)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .help("Back to \(back)")
                .accessibilityLabel("Back to \(back)")
                .keyboardShortcut("[", modifiers: .command)
                Spacer()
                buttons()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }
}

/// The title bar's band behind the title and tabs: the window's own background, ruled off from
/// the page, as a native preference window has it. (The page is drawn up under the title bar, so
/// without it the grouped grey ran on up behind the tabs and they floated over the page.)
private struct HeaderBand: View {
    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                Color(.systemBackground).frame(height: geo.safeAreaInsets.top)
                Divider()
            }
            .ignoresSafeArea(edges: .top)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Hands over the window scene a view ends up in.
private struct SceneReader: UIViewRepresentable {
    let found: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> Reader { Reader(found: found) }
    func updateUIView(_ view: Reader, context: Context) {}

    final class Reader: UIView {
        let found: (UIWindowScene) -> Void

        init(found: @escaping (UIWindowScene) -> Void) {
            self.found = found
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene { found(scene) }
        }
    }
}
#endif

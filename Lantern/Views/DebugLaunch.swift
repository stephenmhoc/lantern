// SPDX-License-Identifier: GPL-3.0-or-later

#if DEBUG
import Foundation
import LlamaKit
import Network
import SwiftData
import UIKit

/// Launch arguments for a Debug build in the simulator
/// (`simctl launch <device> com.merimerimeri.Lantern -seedChats -ui sidebar`):
/// - `-model e2b|e4b`: that Gemma answers for the run (`CatalogModel.launchModel`, not stored); the
///   simulator reports the Mac's memory and runs llama.cpp on the CPU, so E2B is the one to use there.
/// - `-seedChats`: sample chats, once, the newest holding a comparison and a web search.
/// - `-ui welcome|settings|general|modelpage|mac|personalization|sidebar|sidebarhidden|sidebarstress|sidebarframes|search:<text>|find|chat|chathidden|picker|compare|comparepicker|answermenu|composer|composerstop`:
///   opens that a second after launch (`chat` and the last three open the seeded chat first);
///   `answermenu` also opens and closes the last answer's ⋯ menu, printing `MENU` lines;
///   `composer` types in the message box, `composerstop` shows its Stop.
///   `settings` is the root on iPhone and iPad (the General tab on the Mac), `modelpage` Models,
///   `mac` Connections; the Mac also takes `othermac` (Connections › Another Mac), and
///   `pairsheet` (the same, then the pairing sheet for a typed code, as Pair does: the 2.1.4 crash).
///   `sidebarhidden` opens with the sidebar hidden (`chathidden`: on the sample chat); `sidebarstress` hides and shows it 40 times,
///   resizing the window and changing chats, printing `STRESS` lines and `STRESS done` (the AppKit toolbar crash);
///   `sidebarframes` (the Mac) opens the seeded chat, then hides and shows the sidebar once with the
///   title bar's sidebar button, printing its view, x and opacity and the chat's x every 5 ms
///   (`FRAME` lines), ends with `FRAME check PASS|FAIL`, and with
///   `-frameshots <path>` saves the window as drawn mid-animation.
/// - `-ui getready|offlinetest` opens Get Ready or its test (`-offline`: as if there were no connection).
/// - `-ui librarypage|keptpage` opens the sidebar's Library or Kept; `shelf` a shelf as the new chat's
///   page does (`-open <its title>`), `shelfarticle` its first article; `shelves` checks them all.
/// - `-ui library` opens Settings › Library; `-ui librarychat` the seeded chat whose answer looked
///   things up (`librarymenu`: with its sources' menu open, iPhone and iPad). `-libraryState none|starting|ready|empty|folder_missing|no_access|failed`
///   (`-libraryWaiting <n>`: that many files still copying)
///   stands a fake library in for the Mac's everywhere the UI reads one (Settings, the picker, the
///   menu bar), so each state can be seen without causing it (`DebugLibrary`).
/// - iPhone and iPad: `-pack <id>` downloads that library pack from Kiwix at launch, printing `PACK`
///   lines as its state changes, and `PACK done` or `PACK failed`; `-packPause` pauses it part-way first.
/// - The Mac: `-libraryFolder <path>` hands this Mac's bridge that folder at launch (as Choose
///   Folder… does; `""` stops using it).
/// - `-ui ask -ask <text> [-mac]`: asks it in the open chat, to watch the answer being written.
/// - `-ui pairlink -link <lantern://pair…>`: that link, as if opened from another app.
/// - `-ui open -open <title>`: that chat. The Mac: `-ui modelclick` clicks the model button with the
///   mouse and prints `CLICK PASS|FAIL`.
/// - `-ui article`: the library chat with the article it read open (with `-libraryState ready`, a sample).
/// - iPad: `-landscape`. The Mac: `-noBridge` runs only the window: no helper registered or asked, and no iCloud.
/// - `-testflight`: show the build's expiry date in Settings.
/// - `-e2e [-mac] [-library]`: the app's end-to-end check (`scripts/e2e.sh`): a chat through `Engine`; `-mac`
///   picks the paired Mac (on a Mac with none, this Mac) for the run; `-library` also asks a
///   question the Mac's library answers, and passes when the reply looked it up.
/// - `-pairCode <code>`: pairs by a typed code (`DebugPairing`).
/// - The Mac: `-ui pair` opens Pair a Device; `-freshMac` (Debug) unregisters the helper and forgets
///   both pairings, as on a first launch; `-snapshot`, below.
enum DebugLaunch {
    static var arguments: [String] { ProcessInfo.processInfo.arguments }

    static var ui: String? { value(after: "-ui") }

    static func value(after flag: String) -> String? {
        guard let i = arguments.firstIndex(of: flag), arguments.indices.contains(i + 1) else { return nil }
        return arguments[i + 1]
    }

    #if targetEnvironment(macCatalyst)
    /// The Mac: `-dark` or `-light` whatever the system is, and `-snapshot <path>`, which saves
    /// the window as `<path>.png`, and a sheet or popover over it as `-1.png`…, `-snapshotDelay`
    /// seconds after launch (4 unless given), then quits.
    static func snapshot() {
        let style: UIUserInterfaceStyle = arguments.contains("-dark") ? .dark : arguments.contains("-light") ? .light : .unspecified
        func window() -> UIWindow? {
            let all = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            all.forEach { $0.overrideUserInterfaceStyle = style }
            return all.first { !$0.isHidden && type(of: $0) == UIWindow.self }
        }
        _ = window()
        guard let path = value(after: "-snapshot") else { return }
        Task {
            try? await Task.sleep(for: .seconds(value(after: "-snapshotDelay").flatMap(Double.init) ?? 4))
            guard let main = window() else { exit(1) }
            try? await Task.sleep(for: .seconds(0.5))
            // A sheet or popover is a window of its own to AppKit, but its view is UIKit's, in
            // this window's hierarchy: drawn on its own, largest first like AppKit's windows.
            // Other windows (Settings) too.
            let windows = [main] + UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .compactMap { $0.windows.first { !$0.isHidden && type(of: $0) == UIWindow.self } }
                .filter { $0 !== main }
            var views: [UIView] = []
            for window in windows {
                views.append(window)
                var presented = window.rootViewController?.presentedViewController
                while let controller = presented {
                    views.append(controller.view)
                    presented = controller.presentedViewController
                }
            }
            views.sort { $0.bounds.width * $0.bounds.height > $1.bounds.width * $1.bounds.height }
            let contents = views.map { view in
                UIGraphicsImageRenderer(bounds: view.bounds).pngData { _ in
                    view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
                }
            }
            MacUpdater.support?.snapshot(path, contents: contents)
            exit(0)
        }
    }
    #endif

    /// What `RootView` lets `-ui` do.
    struct Hooks {
        let engine: Engine
        var settings: (SettingsPage?) -> Void
        var sheet: (RootView.Sheet) -> Void
        var sidebar: () -> Void
        var toggleSidebar: () -> Void
        var search: (String) -> Void
        var find: () -> Void
        var page: (SidebarPage, [LibraryStep]) -> Void
        var home: (HomeDestination) -> Void
        var open: (_ title: String) -> Void
        var newChat: () -> Void
        var link: (URL) -> Void
        var ask: (String) -> Void
    }

    static func open(in hooks: Hooks) {
        #if targetEnvironment(macCatalyst)
        snapshot()
        #endif
        #if targetEnvironment(macCatalyst)
        if let folder = value(after: "-libraryFolder") {
            Task {
                for _ in 0..<40 where MacServer.shared.status == nil { try? await Task.sleep(for: .milliseconds(500)) }
                do {
                    try await MacServer.shared.setLibraryFolder(folder)
                    print("LIBRARY folder: \(folder.isEmpty ? "none" : folder)")
                } catch {
                    print("LIBRARY folder failed: \(error.localizedDescription)")
                }
            }
        }
        #endif
        #if !targetEnvironment(macCatalyst)
        if arguments.contains("-landscape") {
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
            }
        }
        #endif
        guard let ui else { return }
        Task {
            try? await Task.sleep(for: .seconds(1))
            switch ui {
            case "library": hooks.settings(.library)
            case "librarypage": hooks.page(.library, [])
            case "keptpage": hooks.page(.kept, [])
            #if !targetEnvironment(macCatalyst)
            case "getready": hooks.page(.ready, [])
            case "offlinetest": hooks.page(.ready, [.offlineTest])
            #endif
            case "shelf", "shelfarticle":
                // `-open <title>`: that shelf, as the new chat's page opens it (the first otherwise).
                let engine = hooks.engine
                let title = value(after: "-open")
                guard let shelf = LibraryShelf.all(engine).first(where: { title == nil || $0.title == title }) else { break }
                if ui == "shelf" { hooks.home(.shelf(shelf)) } else if let topic = shelf.topics.first {
                    hooks.page(.library, [.shelf(shelf), .article(shelf.article(topic), from: shelf.title)])
                }
            case "shelves": await checkShelves(hooks.engine)
            case "librarychat", "article": hooks.open(value(after: "-open") ?? libraryTitle)
            case "librarymenu":
                // The line under the answer, its menu open (UIKit's: on the Mac it's AppKit's,
                // which a snapshot doesn't draw).
                hooks.open(libraryTitle)
                try? await Task.sleep(for: .seconds(2))
                await openMenu { $0.accessibilityHint == "Shows the sources" }
            case "welcome": hooks.sheet(.welcome)
            case "pair": hooks.settings(.pairDevice)
            case "settings": hooks.settings(nil)
            case "general": hooks.settings(.general)
            case "mac": hooks.settings(.connections)
            case "othermac", "pairsheet": hooks.settings(.otherMac)  // pairsheet: AddComputerView presents it
            case "modelpage": hooks.settings(.models)
            case "personalization": hooks.settings(.personalization)
            case "sidebar": hooks.sidebar()
            case "sidebarhidden": hooks.toggleSidebar()
            case "find":
                // Find in Chats, from a hidden sidebar (on iPhone, from the chat).
                if UIDevice.current.userInterfaceIdiom != .phone { hooks.toggleSidebar() }
                try? await Task.sleep(for: .seconds(1))
                hooks.find()
            case "sidebarstress": await stressSidebar(hooks)
            #if targetEnvironment(macCatalyst)
            case "sidebarframes": await sidebarFrames(hooks)
            case "modelclick": await clickModel(hooks)
            #endif
            case "pairlink": if let url = value(after: "-link").flatMap(URL.init(string:)) { hooks.link(url) }
            case "ask": if let text = value(after: "-ask") { hooks.ask(text) }
            case "open": if let title = value(after: "-open") { hooks.open(title) }
            case "chat", "picker", "compare", "comparepicker": hooks.open(sampleTitle)
            case "chathidden": hooks.open(sampleTitle); hooks.toggleSidebar()
            case "composer", "composerstop", "newtyping":
                // The message box with something to send, or showing Stop (as while answering).
                // `newtyping`: a new chat with the keyboard up.
                if ui != "newtyping" { hooks.open(sampleTitle) }
                try? await Task.sleep(for: .seconds(1.5))
                let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
                var queue: [UIView] = windows
                while !queue.isEmpty {
                    let view = queue.removeFirst()
                    queue += view.subviews
                    guard let composer = view as? ComposerView else { continue }
                    if ui == "newtyping" {
                        composer.textView.becomeFirstResponder()
                    } else if ui == "composer" {
                        composer.text = "And in summer?"
                    } else {
                        // The chat sets it from the engine as it redraws: hold it on.
                        Task { while true { composer.isRunning = true; try? await Task.sleep(for: .milliseconds(30)) } }
                    }
                }
            case "answermenu":
                hooks.open(sampleTitle)
                try? await Task.sleep(for: .seconds(2))
                await openAnswerMenu()
            case let ui where ui.hasPrefix("search:"):
                hooks.sidebar()
                hooks.search(String(ui.dropFirst("search:".count)))
            default: break
            }
        }
    }

    /// `-ui shelves`: opens every shelf's starting articles as the reader does, and prints any that
    /// aren't there. After a pack's new edition, or a change to `LibraryShelf`.
    private static func checkShelves(_ engine: Engine) async {
        setvbuf(stdout, nil, _IOLBF, 0)
        for _ in 0..<20 where LibraryShelf.all(engine).isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
        let shelves = LibraryShelf.all(engine)
        var missing = 0
        for shelf in shelves {
            for topic in shelf.topics {
                let read = await engine.article(shelf.article(topic).id)
                if read.error != nil || (read.text ?? "").count < 400 {
                    missing += 1
                    print("SHELF missing: \(shelf.title), \(topic.title) (\(topic.path)): \(read.error ?? "\((read.text ?? "").count) characters")")
                }
            }
        }
        #if !targetEnvironment(macCatalyst)
        for article in Readiness.allReading {
            let read = await engine.article(article.id)
            if read.error != nil || (read.text ?? "").count < 400 {
                missing += 1
                print("SHELF missing: Get Ready, \(article.title) (\(article.id))")
            }
        }
        print("SHELF Get Ready \(Readiness.allReading.count)")
        #endif
        print("SHELF \(shelves.isEmpty || missing > 0 ? "FAIL" : "PASS"): \(shelves.map { "\($0.title) \($0.topics.count)" }.joined(separator: ", "))")
    }

    /// `-ui sidebarstress`: hides and shows the sidebar 40 times, resizing the window and moving
    /// between chats and the new chat (the title bar's title and New Chat change) between, and
    /// prints `STRESS` lines: AppKit's toolbar has crashed laying out its items.
    private static func stressSidebar(_ hooks: Hooks) async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let widths: [CGFloat] = [1200, 760, 980, 700, 1400]
        for i in 0..<40 {
            hooks.toggleSidebar()
            #if targetEnvironment(macCatalyst)
            if i % 3 == 2, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0 !== SettingsWindow.shared.scene }) {
                let frame = scene.effectiveGeometry.systemFrame
                scene.requestGeometryUpdate(.Mac(systemFrame: CGRect(x: frame.minX, y: frame.minY,
                                                                     width: widths[(i / 3) % widths.count], height: frame.height)))
            }
            #endif
            switch i % 5 {
            case 1: hooks.open(sampleTitle)
            case 3: hooks.newChat()
            case 4: hooks.open("How a heat pump works")
            default: break
            }
            print("STRESS \(i) \(i % 2 == 0 ? "toggled" : "toggled back")")
            try? await Task.sleep(for: .milliseconds(i % 4 == 0 ? 120 : 450))
        }
        print("STRESS done")
    }

    #if targetEnvironment(macCatalyst)
    /// `-ui sidebarframes`: hides the sidebar, then shows it, printing the title bar's items every
    /// 5 ms through each animation (`FRAME` lines): there should be one sidebar button throughout.
    /// Each line has the sidebar button's view (its address), its x in the window
    /// (as laid out and as drawn) and its opacity, and `FRAME check` says whether it stayed one view,
    /// in one place, opaque, through both.
    private static func sidebarFrames(_ hooks: Hooks) async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0 !== SettingsWindow.shared.scene }
        let window = scene?.windows.first { type(of: $0) == UIWindow.self }
        var views = Set<ObjectIdentifier>(), xs: [CGFloat] = [], alphas: [CGFloat] = [], missing = 0
        // `-frameshots <path>`: the window as drawn mid-animation (its layers' presentation): its
        // title bar's band each frame (`<path>-<step>-<ms>.png`, kept in memory until the end), and
        // the whole window with AppKit's title bar over it at 150 ms (`-full-`).
        var bands: [(String, UIImage)] = [], fullShots: Set<String> = []
        func frameShot(_ path: String, step: String, ms: Int) {
            guard let window else { return }
            let layer = window.layer.presentation() ?? window.layer
            if ms < 600 {
                bands.append((String(format: "%@-%@-%03d", path, step, ms), UIGraphicsImageRenderer(bounds: CGRect(x: 0, y: 0, width: window.bounds.width, height: 60)).image { layer.render(in: $0.cgContext) }))
            }
            if ms >= 150, fullShots.insert(step).inserted {
                let data = UIGraphicsImageRenderer(bounds: window.bounds).pngData { layer.render(in: $0.cgContext) }
                MacUpdater.support?.snapshot(String(format: "%@-full-%@-%03d", path, step, ms), contents: [data])
            }
        }
        // The toolbar is ours (`MacTitleBar`); its items' views are AppKit's, reached by name.
        func items() -> String {
            guard let toolbar = scene?.titlebar?.toolbar else { return "no toolbar" }
            var toggle = "no sidebar button"
            let names = toolbar.items.map { item in
                let name = item.label.isEmpty ? item.itemIdentifier.rawValue.replacingOccurrences(of: "NSToolbar", with: "") : item.label
                guard item.itemIdentifier == .toggleSidebar, let view = item.value(forKey: "view") as? NSObject else { return name }
                // Up the superviews to the window: x as laid out and as drawn (the layers'
                // presentation, mid-animation), and the opacity they multiply to.
                var x: CGFloat = 0, drawnX: CGFloat = 0, alpha: CGFloat = 1, hidden = false
                var node: NSObject? = view
                while let v = node {
                    let frame = v.value(forKey: "frame") as? CGRect ?? .zero
                    x += frame.minX
                    let layer = v.value(forKey: "layer") as? CALayer
                    drawnX += layer?.presentation()?.frame.minX ?? layer?.frame.minX ?? frame.minX
                    alpha *= (v.value(forKey: "alphaValue") as? CGFloat ?? 1) * CGFloat(layer?.presentation()?.opacity ?? 1)
                    hidden = hidden || (v.value(forKey: "hidden") as? Bool ?? false)
                    node = v.value(forKey: "superview") as? NSObject
                }
                if hidden { alpha = 0 }
                views.insert(ObjectIdentifier(view))
                xs += [x, drawnX]
                alphas.append(alpha)
                toggle = String(format: "button %@ x %.1f drawn %.1f alpha %.2f", String(describing: Unmanaged.passUnretained(view).toOpaque()), x, drawnX, alpha)
                return name
            }
            if toggle == "no sidebar button" { missing += 1 }
            // Where the chat is as drawn, to see the column's animation.
            if let window {
                var queue: [UIView] = [window]
                while !queue.isEmpty {
                    let view = queue.removeFirst()
                    if view.next is ChatViewController {
                        var x: CGFloat = 0
                        var layer: CALayer? = view.layer
                        while let l = layer { x += (l.presentation() ?? l).frame.minX; layer = l.superlayer }
                        toggle += String(format: " | chat drawn %.1f", x)
                        break
                    }
                    queue += view.subviews
                }
            }
            return toggle + " | " + names.joined(separator: " | ")
        }
        func check() -> String {
            let spread = (xs.max() ?? 0) - (xs.min() ?? 0)
            let pass = views.count == 1 && missing == 0 && spread <= 0.5 && (alphas.min() ?? 0) >= 0.999
            return String(format: "%@: %d view(s), %d frame(s) without it, x within %.2f pt, least alpha %.2f",
                          pass ? "PASS" : "FAIL", views.count, missing, spread, alphas.min() ?? 0)
        }
        // A chat with a title, to see where the title goes.
        hooks.open(sampleTitle)
        try? await Task.sleep(for: .seconds(1))
        for step in ["hide", "show"] {
            let start = Date.now
            // As a click on the sidebar button does: its action, to its target.
            if let item = scene?.titlebar?.toolbar?.items.first(where: { $0.itemIdentifier == .toggleSidebar }), let action = item.action {
                UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
            } else {
                hooks.toggleSidebar()
            }
            while Date.now.timeIntervalSince(start) < 1 {
                print("FRAME \(step) \(Int(Date.now.timeIntervalSince(start) * 1000))ms: \(items())")
                if let path = value(after: "-frameshots") { frameShot(path, step: step, ms: Int(Date.now.timeIntervalSince(start) * 1000)) }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        print("FRAME check \(check())")
        for (path, image) in bands { try? image.pngData()?.write(to: URL(fileURLWithPath: path + ".png")) }
        print("FRAME done")
    }
    #endif

    #if targetEnvironment(macCatalyst)
    /// `-ui modelclick`: clicks the title bar's model button with the mouse: prints `CLICK PASS` if its menu opened.
    private static func clickModel(_ hooks: Hooks) async {
        setvbuf(stdout, nil, _IOLBF, 0)
        hooks.open(sampleTitle)
        try? await Task.sleep(for: .seconds(1.5))
        let hit = MacUpdater.support?.click(right: 100, top: 26) ?? "no support"
        try? await Task.sleep(for: .seconds(1))
        let roots = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).compactMap(\.rootViewController)
        func presents(_ c: UIViewController) -> Bool { c.presentedViewController != nil || c.children.contains(where: presents) }
        print("CLICK \(roots.contains(where: presents) ? "PASS" : "FAIL"): landed on \(hit)")
    }
    #endif

    /// Opens the lowest button `matching` finds as a tap does, and leaves it open.
    private static func openMenu(matching: (UIButton) -> Bool) async {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var queue: [UIView] = windows
        var found: [UIButton] = []
        while !queue.isEmpty {
            let view = queue.removeFirst()
            queue += view.subviews
            if let button = view as? UIButton, matching(button), button.window != nil, !button.isHidden { found.append(button) }
        }
        guard let button = found.max(by: { $0.convert($0.bounds, to: nil).maxY < $1.convert($1.bounds, to: nil).maxY }),
              let interaction = button.contextMenuInteraction else { return print("MENU no button") }
        let present = NSSelectorFromString("_presentMenuAtLocation:")
        guard interaction.responds(to: present) else { return print("MENU can't present") }
        typealias Present = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        unsafeBitCast(interaction.method(for: present), to: Present.self)(interaction, present, CGPoint(x: button.bounds.midX, y: button.bounds.midY))
    }

    /// `-ui answermenu`: opens the last answer's ⋯ menu as a click does, closes it, and prints
    /// `MENU` lines saying whether the button still shows its symbol (it vanished on the Mac).
    private static func openAnswerMenu() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var queue: [UIView] = windows
        var found: [UIButton] = []
        while !queue.isEmpty {
            let view = queue.removeFirst()
            queue += view.subviews
            if let button = view as? UIButton, button.accessibilityLabel == "More", button.window != nil, !button.isHidden {
                found.append(button)
            }
        }
        guard let button = found.max(by: { $0.convert($0.bounds, to: nil).maxY < $1.convert($1.bounds, to: nil).maxY }) else {
            print("MENU no button")
            return
        }
        func state(_ when: String) {
            let image = button.imageView
            print("MENU \(when): highlighted \(button.isHighlighted), image \(image?.image != nil), hidden \(image?.isHidden ?? true), alpha \(image?.alpha ?? 0), frame \(image?.frame ?? .zero), button \(button.bounds.size)")
        }
        state("before")
        guard let interaction = button.contextMenuInteraction else {
            print("MENU no context menu interaction: an AppKit pull-down button")
            return
        }
        let present = NSSelectorFromString("_presentMenuAtLocation:")
        guard interaction.responds(to: present) else { print("MENU can't present"); return }
        typealias Present = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        unsafeBitCast(interaction.method(for: present), to: Present.self)(interaction, present, CGPoint(x: button.bounds.midX, y: button.bounds.midY))
        try? await Task.sleep(for: .seconds(1.5))
        state("open")
        interaction.dismissMenu()
        try? await Task.sleep(for: .seconds(1.5))
        state("closed")
    }

    static let sampleTitle = "Keeping bread fresh"
    static let libraryTitle = "Treating frostbite"

    static func seed(_ context: ModelContext) {
        seedLibraryChat(context)
        seedCodeChat(context)
        let sample = sampleTitle
        guard arguments.contains("-seedChats"),
              (try? context.fetchCount(FetchDescriptor<Conversation>(predicate: #Predicate { $0.title == sample }))) == 0 else { return }
        let day: TimeInterval = 86_400
        let device = CatalogModel.recommended.name
        let samples: [(String, TimeInterval)] = [
            ("How a heat pump works", -3_600),
            ("Packing list for a weekend hike", -1.2 * day),
            ("Vegetable bed rotation", -2 * day),
            ("Friendlier email wording", -3 * day),
            ("Ideas for a rainy afternoon", -5 * day),
            ("What a Fourier transform is", -20 * day),
            ("Sourdough starter schedule", -40 * day),
        ]
        for (title, age) in samples {
            let c = Conversation(mode: .device)
            c.title = title
            c.lastActive = Date(timeIntervalSinceNow: age)
            c.created = c.lastActive
            c.messages = [
                StoredMessage(isUser: true, content: title + "?"),
                StoredMessage(isUser: false, content: "Here's a short answer about \(title.lowercased()).", footnote: device),
            ]
            if title.hasPrefix("How") || title.hasPrefix("Packing") { c.keep(true, message: c.messages[1].id) }
            context.insert(c)
        }

        // A chat with a web search, then a question answered twice: by this device's model (A)
        // and by the Mac's, thinking (B).
        let chat = Conversation(mode: .mac)
        chat.title = sampleTitle
        chat.macModel = "inkling-2-mini:latest"
        chat.webSearch = true
        chat.lastActive = .now
        var searched = StoredMessage(isUser: false)
        searched.searches = [
            WebSearch(query: "how long does sourdough stay fresh", results: [
                .init(title: "Storing sourdough bread", url: "https://www.example.com/storing-sourdough",
                      content: "Sourdough keeps for three to five days at room temperature…"),
                .init(title: "Why sourdough lasts longer", url: "https://www.example.org/sourdough-shelf-life",
                      content: "Its acidity slows staling and mould."),
            ]),
        ]
        searched.content = "A sourdough loaf stays good for **three to five days** at room temperature. Its acidity slows both staling and mould, so it outlasts most yeasted breads."
        searched.footnote = device
        searched.metrics = ReplyMetrics(modeRaw: Mode.device.rawValue, modelTitle: device)
        // What Show Reply Stats shows.
        searched.metrics?.promptTokens = 1_284
        searched.metrics?.generatedTokens = 46
        searched.metrics?.generateSeconds = 1.9
        searched.metrics?.tokensPerSecond = 24.2
        searched.metrics?.totalSeconds = 4.6

        let compareID = UUID()
        var a = ReplyMetrics(modeRaw: Mode.device.rawValue, modelTitle: device)
        a.compareID = compareID
        a.thinking = false
        var b = ReplyMetrics(modeRaw: Mode.mac.rawValue, macModel: chat.macModel, modelTitle: "Inkling 2 Mini")
        b.compareID = compareID
        b.thinking = true
        var reply = StoredMessage(isUser: false)
        reply.content = """
        Keep it **cut side down** on a wooden board for the first day, then in a bread bag or box.

        1. **Day 1:** leave it uncovered, crust out, cut side on the board.
        2. **Days 2–3:** a paper or cloth bag; plastic softens the crust.
        3. **Longer:** slice it and freeze; toast slices straight from the freezer.

        Avoid the fridge: it goes stale faster there than on the counter.
        """
        reply.thinking = "The user wants storage advice. Cover crust, cut side, fridge vs freezer."
        reply.thoughtSeconds = 5
        reply.footnote = "Inkling 2 Mini"
        reply.metrics = b
        var older = StoredMessage(isUser: false)
        older.content = """
        Sourdough keeps well for **2–3 days** at room temperature:

        - Store it **cut side down** on a board so the crumb doesn't dry out.
        - After the first day, use a **paper bag** or a bread box.
        - For longer, **slice and freeze** it:

        ```text
        freezer bag → up to 3 months
        toast from frozen
        ```

        Don't refrigerate it; that makes it stale faster.
        """
        older.footnote = device
        older.metrics = a
        reply.versions = [ReplyVersion(older)]
        chat.messages = [
            StoredMessage(isUser: true, content: "How long does a sourdough loaf stay fresh?"), searched,
            StoredMessage(isUser: true, content: "What's the best way to keep it fresh for a few days?"), reply,
        ]
        context.insert(chat)
        try? context.save()
    }
}

extension DebugLaunch {
    /// Code (with a line too long for any screen), a table, a quote and a link no answer may open.
    static func seedCodeChat(_ context: ModelContext) {
        let title = "Batch rename in Python"
        guard arguments.contains("-seedChats"),
              (try? context.fetchCount(FetchDescriptor<Conversation>(predicate: #Predicate { $0.title == title }))) == 0 else { return }
        let c = Conversation(mode: .device)
        c.title = title
        c.lastActive = Date(timeIntervalSinceNow: -7_200)
        c.created = c.lastActive
        c.messages = [
            StoredMessage(isUser: true, content: "How do I rename a folder of photos by date?"),
            StoredMessage(isUser: false, content: """
            Use `pathlib` and each file's own date:

            ```python
            from datetime import datetime
            from pathlib import Path

            for photo in sorted(Path("photos").glob("*.jpg")):
                taken = datetime.fromtimestamp(photo.stat().st_mtime)
                photo.rename(photo.with_name(f"{taken:%Y-%m-%d %H.%M.%S} {photo.stem}{photo.suffix.lower()}"))
            ```

            Then check the first few:

            ```sh
            ls photos | head
            ```

            | Part | Meaning |
            |---|---|
            | `%Y-%m-%d` | Year, month, day |
            | `%H.%M` | Hour and minute |

            > Try it on a copy of the folder first.

            See [pathlib](https://docs.python.org/3/library/pathlib.html), not [this](lantern://pair?x=1).
            """, footnote: CatalogModel.recommended.name),
        ]
        context.insert(c)
    }

    /// A chat answered by a Mac's model that searched the library, read an article's section, and
    /// searched again: the line under the answer and its menu. Seeded once, beside the others.
    static func seedLibraryChat(_ context: ModelContext) {
        let title = libraryTitle
        guard arguments.contains("-seedChats"),
              (try? context.fetchCount(FetchDescriptor<Conversation>(predicate: #Predicate { $0.title == title }))) == 0 else { return }
        let chat = Conversation(mode: .mac)
        chat.title = title
        chat.macModel = "inkling-2-mini:latest"
        chat.librarySearch = true
        chat.lastActive = Date(timeIntervalSinceNow: -60)
        var reply = StoredMessage(isUser: false)
        reply.lookups = [
            LibraryLookup(tool: LibraryLookup.searchToolName, query: "frostbite treatment", results: [
                .init(id: "mdwiki_en_all/Frostbite", title: "Frostbite", source: "MDWiki Medical Encyclopedia",
                      excerpt: "Frostbite is skin damage due to freezing. Treatment is by rewarming in warm water…"),
                .init(id: "wikipedia_en_medicine/Hypothermia", title: "Hypothermia", source: "WikiMed Medical Encyclopedia",
                      excerpt: "Hypothermia is a core body temperature below 35 °C…"),
                .init(id: "wikipedia_en_all/Trench_foot", title: "Trench foot", source: "Wikipedia",
                      excerpt: "Trench foot is a medical condition caused by prolonged exposure of the feet to damp…"),
            ]),
            LibraryLookup(tool: LibraryLookup.readToolName, id: "mdwiki_en_all/Frostbite", section: "Treatment",
                          title: "Frostbite", sourceTitle: "MDWiki Medical Encyclopedia",
                          text: "Rewarming should be done in water at 37–39 °C for 15–30 minutes…",
                          sections: ["Signs and symptoms", "Causes", "Diagnosis", "Prevention", "Treatment", "Prognosis"],
                          total: 26_782),
            LibraryLookup(tool: LibraryLookup.searchToolName, query: "rewarming frostbite blisters", results: [
                .init(id: "wikivet_en_all/Frostbite", title: "Frostbite", source: "WikiVet",
                      excerpt: "Clear blisters may be drained; haemorrhagic blisters are left intact…"),
            ]),
        ]
        reply.content = """
        Get somewhere warm first, and only rewarm once the skin won't freeze again.

        1. **Rewarm in warm water**, 37–39 °C, for 15–30 minutes, until the skin is soft and red or purple.
        2. **Don't rub it** or use direct heat such as a fire or heater: numb skin burns easily.
        3. **Leave blisters alone**, and wrap the area loosely in dry, sterile dressings.

        Get medical care for anything beyond numb, pale skin. (From MDWiki's article on frostbite.)
        """
        reply.footnote = "Inkling 2 Mini"
        reply.metrics = ReplyMetrics(modeRaw: Mode.mac.rawValue, macModel: chat.macModel, modelTitle: "Inkling 2 Mini")
        chat.messages = [StoredMessage(isUser: true, content: "How do I treat frostbite?"), reply]
        context.insert(chat)
        try? context.save()
    }
}

/// `-libraryState <state>`: a fake library standing in for the answering Mac's (and this Mac's),
/// so Settings › Library, the picker's row and the menu bar can be seen in each state: the
/// sources are the library Lantern was planned against.
enum DebugLibrary {
    /// The sample chat's article, for the reader.
    static func article(_ id: String) -> LibraryLookup? {
        guard id == "mdwiki_en_all/Frostbite" else { return nil }
        var found = LibraryLookup.read(id)
        found.title = "Frostbite"
        found.sourceTitle = "MDWiki Medical Encyclopedia"
        found.text = """
        Frostbite is a skin injury that occurs when exposed to extreme low temperatures, causing the freezing of the skin or other tissues, commonly affecting the fingers, toes, nose, ears, cheeks and chin areas.

        ## Signs and symptoms
        Areas that are usually affected include cheeks, ears, nose, fingers and toes. Frostbite is often preceded by frostnip.
        ### First degree
        - Superficial damage to the skin
        - White, stiff areas over a red, swollen base

        ## Prevention
        Factors that can contribute to frostbite include extreme cold, inadequate clothing, wet clothes and wind chill. Cover the skin and scalp, keep moving, and change out of wet clothing.

        ## Treatment
        Rewarming should be done in water at 37–39 °C for 15–30 minutes. It should not be started if there is a chance of the part freezing again before reaching care.

        Rubbing, massaging or applying snow to the area is not recommended. Ibuprofen and tetanus vaccination may be given if they aren't contraindicated.
        ### Surgery
        Debridement or amputation of dead tissue is usually delayed, so its extent can be seen.

        ## Prognosis
        A number of long-term effects can occur, including sensitivity to cold, numbness and joint pain.
        """
        return found
    }

    static let fake: LibraryInfo? = {
        guard let raw = DebugLaunch.value(after: "-libraryState") else { return nil }
        let state = LibraryInfo.State(rawValue: raw) ?? .ready
        let waiting = DebugLaunch.value(after: "-libraryWaiting").flatMap(Int.init) ?? 0
        let message: String = switch state {
        case .failed: "Cannot read chars. Input/output error"
        case .empty where waiting > 0: waiting == 1 ? "1 file in “Offline” is still copying." : "\(waiting) files in “Offline” are still copying."
        default: ""
        }
        let gb: Int64 = 1_000_000_000
        typealias Source = LibraryInfo.Source
        let sources: [Source] = [
            Source(id: "wikivet_en_all", title: "WikiVet", pages: 7_012, bytes: 54_000_000, date: "2026-02-01", search: "full", searched: true, duplicate: false),
            Source(id: "mdn_en_all", title: "MDN Web Docs", pages: 25_034, bytes: 560_000_000, date: "2026-10-01", search: "full", searched: true, duplicate: false),
            Source(id: "mdwiki_en_all", title: "MDWiki Medical Encyclopedia", pages: 71_701, bytes: 10 * gb, date: "2025-11-14", search: "full", searched: true, duplicate: false),
            Source(id: "wikipedia_en_medicine", title: "WikiMed Medical Encyclopedia", pages: 104_212, bytes: 1_700_000_000, date: "2026-10-03", search: "full", searched: true, duplicate: false),
            Source(id: "gutenberg_mul_all", title: "Project Gutenberg Library", pages: 286_102, bytes: 184 * gb, date: "2026-05-01", search: "titles", searched: true, duplicate: false),
            Source(id: "wikipedia_en_all", title: "Wikipedia", pages: 10_912_334, bytes: 119 * gb, date: "2026-08-01", search: "full", searched: true, duplicate: false),
            Source(id: "wikipedia_en_all_nopic", title: "Wikipedia", pages: 8_516_991, bytes: 49 * gb, date: "2026-06-17", search: "full", searched: false, duplicate: true),
            Source(id: "stackoverflow.com_en_all", title: "Stack Overflow", pages: 31_500_120, bytes: 107 * gb, date: "2026-07-01", search: "full", searched: true, duplicate: false),
            Source(id: "irp.fas.org_en_medicine", title: "Military Medicine", pages: 2, bytes: 62_000_000, date: "2025-03-01", search: "full", searched: true, duplicate: false),
        ]
        let listed = state == .ready || state == .failed || state == .starting
        // Devices never get the folder's path: only this Mac's admin status has it.
        return LibraryInfo(state: state, message: message, folder: state == .none ? "" : "Offline",
                           path: state == .none || !Device.isMac ? nil : NSHomeDirectory() + "/Offline",
                           sources: listed ? sources : [], waiting: waiting)
    }()
}

/// `-pairCode <code>`: pairs with the Mac showing that code, as Settings › Connections' Enter Code does
/// (Bonjour, then the proof), and prints `PAIR …` lines. Never prints the token.
@MainActor
enum DebugPairing {
    static func run(_ engine: Engine) async {
        guard let code = DebugLaunch.value(after: "-pairCode") else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        let browser = BridgeBrowser()
        browser.start()
        defer { browser.stop() }
        for _ in 0..<(DebugLaunch.value(after: "-pairAt") == nil ? 40 : 4) where browser.advertised.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
        print("PAIR found: \(browser.found.map { $0.name + ($0.fingerprint == nil ? " (no fingerprint)" : "") })\(browser.problem.map { " problem: " + $0 } ?? "")")
        // `-pairAt <host:port>@<fingerprint>`: that bridge instead of Bonjour's (a Debug build may
        // not have local network access granted yet).
        var bridges = browser.advertised
        if let at = DebugLaunch.value(after: "-pairAt")?.split(separator: "@"), at.count == 2,
           let colon = at[0].lastIndex(of: ":"), let port = NWEndpoint.Port(String(at[0][at[0].index(after: colon)...])) {
            bridges = [.init(name: "Bridge at \(at[0])", fingerprint: String(at[1]),
                             endpoint: .hostPort(host: .init(String(at[0][..<colon])), port: port))]
        }
        do {
            let paired = try await MacPairing.pair(code: code, device: Device.pairingName, bridges: bridges)
            engine.mac.configure(name: paired.name, lan: paired.lan, tailnet: paired.tailnet)
            await engine.mac.resolve()
            print("PAIR ok: \(paired.name) lan=\(paired.lan) tailnet=\(paired.tailnet.isEmpty ? "-" : paired.tailnet) route=\(engine.mac.route.label) models=\(engine.mac.models)")
        } catch {
            print("PAIR failed: \(error.localizedDescription)")
        }
    }
}

/// `-e2e [-mac]`: the app's one end-to-end check, run by `scripts/e2e.sh`. Through `Engine`, in a
/// store of its own (no chats touched): send a question and get an answer, retry it, then reopen
/// the chat (the model unloaded, so it comes back from its saved state) and ask a follow-up.
/// Prints `E2E PASS|FAIL` lines and `E2E done`.
@MainActor
enum EndToEnd {
    private static var ran = false

    static func run(_ engine: Engine) async {
        guard DebugLaunch.arguments.contains("-e2e"), !ran else { return }
        ran = true
        setvbuf(stdout, nil, _IOLBF, 0)  // each line as it's printed, even into a pipe
        var failed = false
        func check(_ what: String, _ ok: Bool) {
            print("E2E \(ok ? "PASS" : "FAIL"): \(what)")
            if !ok { failed = true }
        }
        defer { print(failed ? "E2E done: FAILED" : "E2E done: ok") }
        guard let container = try? ModelContainer(
            for: Conversation.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)) else { return check("a store opens", false) }
        let mac = DebugLaunch.arguments.contains("-mac")
        let chat = Conversation(mode: mac ? .mac : .device)
        chat.thinking = .off
        chat.webSearch = false
        container.mainContext.insert(chat)
        try? container.mainContext.save()
        func idle() async {
            repeat { try? await Task.sleep(for: .milliseconds(200)) } while engine.isBusy
            let m = chat.messages.last
            print("E2E reply: \((m?.content ?? "").prefix(80).debugDescription) | \(m?.footnote ?? "") | error: \(m?.error ?? "none")")
        }
        func answered() -> Bool {
            guard let m = chat.messages.last else { return false }
            return !m.isUser && m.finished && m.error == nil && !m.content.isEmpty
        }
        let selected = ModelSelection.shared
        check("the run's model is picked (\(selected.title))", selected.mode == (mac ? .mac : .device))
        if !mac { check("\(engine.store.model.name) is downloaded", engine.store.isReady) }
        if mac {
            // The Mac's catalog first, so the answer can be checked against the model it runs.
            await engine.answeringLink.resolve()
            print("E2E mac: \(engine.answeringLink.computerName) runs \(engine.answeringLink.modelName.isEmpty ? "nothing" : engine.answeringLink.modelName) (catalog: \(engine.answeringLink.catalog == nil ? "none, an older bridge" : "\(engine.answeringLink.available.count) models"))")
        }

        engine.send("In one sentence, what is a lantern?", in: chat)
        await idle()
        check("a question gets an answer", answered() && chat.messages.count == 2)
        let named = chat.messages.last?.metrics?.modelTitle ?? ""
        check("the answer names the picked model (\(named))", !named.isEmpty && named == selected.title)
        let first = chat.messages.last?.content

        engine.retry(in: chat)
        await idle()
        check("retry answers again", answered() && chat.messages.count == 2)
        check("retry keeps the first answer as a version", chat.messages.last?.versions?.first?.content == first)

        // Reopen: the model is freed (its state saved) and loaded again for the chat.
        try? await Task.sleep(for: .seconds(1))
        engine.unload()
        try? await Task.sleep(for: .seconds(1))
        if !mac {
            let saved = FileManager.default.subpaths(atPath: Engine.stateDirectory(for: chat).path) ?? []
            check("the chat's state is saved", !saved.isEmpty)
        }
        engine.prepare(chat)
        engine.send("Now say that in French.", in: chat)
        await idle()
        check("the reopened chat answers a follow-up", answered() && chat.messages.count == 4)

        // Edit & Resend, on a chat whose start had left the model's context: the history begins
        // again from what's left (it began past the end, and the chat could never answer again).
        chat.historyStart = 3
        chat.rewind(to: 2)
        engine.send("Now say that in German.", in: chat)
        await idle()
        check("an edited message in a long chat is answered", answered() && chat.messages.count == 4)
        engine.forgetState(for: chat)

        if mac, DebugLaunch.arguments.contains("-library") { await library(engine, container: container, check: check) }
    }

    /// `-library`: a question the Mac's library covers, in a chat with Search Your Library on. The
    /// reply has to have looked it up and found something.
    private static func library(_ engine: Engine, container: ModelContainer, check: (String, Bool) -> Void) async {
        let link = engine.answeringLink
        await link.refreshCatalog()
        let library = link.library
        print("E2E library: \(library?.state ?? "none, an older bridge") (\(library?.searchedSources.count ?? 0) sources searched)")
        check("the Mac's library is ready", link.hasLibrary)
        let chat = Conversation(mode: .mac)
        chat.thinking = .off
        chat.webSearch = false
        chat.librarySearch = true
        container.mainContext.insert(chat)
        try? container.mainContext.save()
        engine.send("Using my library: what's the first aid for frostbite?", in: chat)
        repeat { try? await Task.sleep(for: .milliseconds(200)) } while engine.isBusy
        let reply = chat.messages.last
        let lookups = reply?.lookups ?? []
        print("E2E library lookups: \(lookups.map { $0.isSearch ? "search “\($0.query ?? "")” → \($0.results.count)\($0.error.map { " (\($0))" } ?? "")" : "read \($0.id ?? "")\($0.error.map { " (\($0))" } ?? "")" })")
        check("the library question gets an answer", reply.map { !$0.isUser && $0.finished && $0.error == nil && !$0.content.isEmpty } ?? false)
        check("the reply looked in the library and found something",
              lookups.contains { $0.error == nil && (!$0.results.isEmpty || $0.text != nil) })
        // What goes back to the Mac with the next question: byte for byte the same each time.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let render = { try? encoder.encode(BridgeAPI.messages(chat.messages.compactMap(\.chatMessage))) }
        let first = render()
        check("the reply's history renders the same twice", first != nil && first == render())
        engine.forgetState(for: chat)
    }
}
#endif

#if DEBUG && !targetEnvironment(macCatalyst)
/// `-pack <pack or model id>`: its download as its buttons do it, or watched (`-packWatch`).
@MainActor
enum DebugPack {
    static func run() async {
        guard let id = DebugLaunch.value(after: "-pack") else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        let store = LibraryStore.shared, args = DebugLaunch.arguments
        if let model = CatalogModel.all.first(where: { $0.id == id }) {
            let models = ModelStore.shared
            return await watch("\(id)", watchOnly: args.contains("-packWatch"), start: { models.download(model) }) {
                let state = models.state(of: model)
                return ("\(state)", models.isDownloaded(model))
            }
        }
        guard let pack = LibraryPack.all.first(where: { $0.id == id }) else { return print("PACK none called \(id)") }
        if args.contains("-packPause") || args.contains("-packCancel") {
            store.download(pack, cellular: true)
            while true {
                if case .downloading(let p) = store.state(of: pack), p > 0.1 { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if args.contains("-packPause") { store.pause(pack) } else { store.cancel(pack) }
            try? await Task.sleep(for: .seconds(1))
            print("PACK stopped as \(store.state(of: pack))")
        }
        await watch(id, watchOnly: args.contains("-packWatch"), start: { store.download(pack, cellular: true) }) {
            let state = store.state(of: pack)
            return ("\(state)", state == .ready)
        }
        guard store.state(of: pack) == .ready else { return }
        let found = await store.local.search("travel", limit: 2).map(\.title)
        print("PACK found: \(store.files) \(store.sources.map(\.title)) \(found)")
        if args.contains("-packRemove") {
            store.remove(pack)
            try? await Task.sleep(for: .seconds(1))
            let left = (try? FileManager.default.contentsOfDirectory(atPath: Folders.library.path)) ?? []
            print("PACK removed: \(store.state(of: pack)), left \(left)")
        }
    }

    private static func watch(_ name: String, watchOnly: Bool, start: () -> Void, state: () -> (text: String, done: Bool)) async {
        print("PACK \(name): \(state().text)")
        if !watchOnly { start() }
        var last = "", quiet = 0
        while quiet < 150 {
            let now = state()
            if now.text != last { print("PACK \(now.text)"); last = now.text; quiet = 0 } else { quiet += 1 }
            if now.done { return print("PACK \(name) done") }
            if now.text.hasPrefix("failed") { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
        print("PACK \(name) unchanged for 30 s")
    }
}
#endif

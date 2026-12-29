# Lantern

An assistant that keeps working in an internet or power outage. iPhone and iPad, iOS 18.1+, and the
Mac through Mac Catalyst (the same target; see The Mac). Swift 6 with MainActor default isolation, SwiftData. Lantern 2.0 is deliberately small: few features, each
finished. When in doubt, delete.

Every chat is answered by the one model picked in Settings › Models (`ModelSelection`, UserDefaults
`model.selection`): per device, never synced. The places it can be:

- **This device's Gemmas** (`ModelStore`, iPhone and iPad): the ones its memory runs
  (`CatalogModel.offered`): E4B (4.2 GB) on 8 GB devices, E2B (2.6 GB) on any (the 12B was tried
  and dropped: its files are retired). Each comes with its MTP drafter (faster, same output) and
  vision projector, as one download. Several may be downloaded; one is in memory. A chat stores
  only where its last reply came from, so any device continues any chat with its own pick (the
  chats sync through iCloud: `ChatStore`), and every reply records the model that wrote it
  (`ReplyMetrics.modelTitle`).
- **The paired Mac** (`Mode.mac`, `MacLink(slot: .paired)`): whatever its Splash serves, through
  Lantern's bridge (`Bridge/README.md`): home network first, tailnet second. Never call it "cloud".
- **This Mac** (Catalyst, `MacLink(slot: .own)`): the Mac's own bridge and Splash, on 127.0.0.1.

A Mac serves one model at a time from the bridge's catalog (Inkling 2 Mini, Qwen 4 35B-A3B, each
offered to the Macs with the memory Splash's list gives it: Inkling at 36 GB, its compact variants
`UD-IQ3_XXS` at 24 and `UD-Q2_K_XL` at 16, Qwen at 24): a Mac offers the variant its memory fits,
its own model id, still "Inkling 2 Mini" with a quiet "· compact" in Settings (`variant`).
Picking another of its models in Settings › Models switches it for every device that uses it.
Thinking follows the model's listed `thinking` flag ("high", or "none", which the bridge makes
"minimal"). The bridge's 503 and the catalog's `loading` mean Splash is starting a model: shown as
such, rechecked. Pairing (`MacPairing`) is by the QR code's link or by the code it shows, typed and
proved to a Mac found by Bonjour. The pair response names the Mac's tailnet address; each device
signs in to Tailscale itself ("Sign in with Tailscale": TailscaleKit on iPhone and iPad, the
bridge's tsnet node on a Mac).

`Mode`'s raw values (`fast`, `smart`, `qwen`, `mac`, `apple`) are stored, so all still decode:
everything but `mac` means this device (`Mode.device` is `fast`), and `Conversation.repairModes`
moves old chats over at launch. A chat's `mode`/`macModel` record where its last reply came from;
what answers next is the selection (`Conversation.answeringMode`, `modelTitle` derive from it).
Apple Intelligence only names chats (`ChatTitler`).

## Layout

- `Packages/LlamaKit`: the llama.cpp wrapper (`LlamaModel` with the drafter, hand-written
  `ChatTemplate`s) and the `lantern-smoke` Mac CLI. Its Qwen template and non-rewinding paths stay.
- `Lantern/Engine`: `Engine` owns the one generation (send, stop, retry, compare, `prepare`, saved
  state, leaving the app); `ModelSelection` the pick; `ModelContracts` (`ModelPlace`,
  `AvailableModel`, `MacProblem`); `ModelCatalog` the Gemmas and their options; `ModelStore` their
  files; `Downloads` the one background session (`DownloadOwner`: the models and the packs);
  `LibraryStore` the library on this device (`LibraryPack.all`, checked and updated),
  `KiwixCatalog` its newest editions, `LocalLibrary` ZimCore over them, `LibraryShelf` its archives as
  shelves (First Aid, not WikiMed) with articles to start from; `MacLink`/`MacLink+Models`/`BridgeAPI`/`MacPairing`/`Tailnet` the Macs; `WebSearcher`
  Tavily; `ChatTitler` titles.
- `Lantern/Chat`: the chat screen, in UIKit (`ChatViewController`; `ChatScreen` at its end is the
  SwiftUI wrapper with the title and `ChatBanner`). `ComposerView` (one row, a
  glass capsule 48 pt high, 44 on the Mac, that grows to six lines; attach is a circle beside it, on
  the Mac a paperclip inside it; Send and Stop one filled circle, amber with a black glyph, grey with
  nothing to send; `Chrome.sideInset` from the sides, where the header's outer items end: 20 pt on the
  Mac and iPad, 16 on iPhone; `columnInsets`, the text centred at `maxTextWidth` 680 when there's room),
  `MessageCells` (an answer: the web searches' line, the text, a `SourceCard` per library article read,
  then the footer: model, Copy, Try Again on the last one, ⋯; the ⋯ menu is iPad-style on the Mac: an
  AppKit pull-down lost its symbol), `AnswerView` (an answer's text and code blocks as views of their
  own, the unchanged ones left alone while it streams; also Compare's), `Markdown`, `ArticleReader`
  (a library article beside the chat, a sheet where it's narrow; the Mac away, the text the reply
  kept), `Attachments`, `ModelPicker` (`ModelButton`, the top bar's: iPhone's has the chat's title
  over the model; `ModelMenu`: the model's row, Think First, Search the Web, Search Your Library;
  `MacModelItem`), `EmptyChatView` (the page Lantern opens on: the flame, "Ask anything" and the glow, then
  up to four of the library's shelves and what was last kept; only the flame with neither, or over the
  keyboard), `UsedSentences` (which of an article's sentences the answer used, for the reader to mark),
  `Palette` (its colours).
  The look is "Clear, lit": a white or black page, the glow only on a new chat, amber for what's
  yours or can act, neutral cards for the rest.
- `Lantern/Data`: `Conversation` (the one stored model), `ChatStore` (its container) and `Kept`
  (kept answers and articles).
- `Lantern/Compare`: `CompareView`, two answers side by side with Continue With.
- `Lantern/Views`: `RootView` (one window, one `NavigationSplitView`: the chats and the open chat side
  by side on iPad and the Mac, one behind the other on iPhone, which opens on the chat
  (`preferredCompactColumn`). On iPhone and iPad **the sidebar is the system's and stays stock**: a
  `.sidebar` list with its own selection, title, `.searchable`, sidebar and back buttons, Settings as
  a gear at the top right with the system's badge, and on iPhone New Chat beside the search field (before iOS 26 the badge is
  in the symbol, and New Chat is at the bottom with search at the top);
  no drawer, header, row highlight or pill of our own. Over the chats are Get Ready (iPhone and
  iPad: `GetReadyView`), Library and Kept (`SidebarPage`), which open in the chat's place (`LibraryPage`). Rename and Delete by swipe or menu; New Chat,
  a plain glass `square.and.pencil`, is the chat's top bar's one trailing item, at the far right
  always, on iPhone, iPad and the Mac; the
  Mac's title bar is below), `ModelsView`
  (Settings › Models: every model on this device and the Macs, downloads, picking; on a Mac,
  On This Mac is never blank: built-in rows until the bridge answers; Splash is a section of its
  own under it, its version and its one fix; a model Splash is missing or too old for has a
  Download that updates Splash first, in the bridge: `update_splash`),
  `ModelSetupView` (the welcome only), `SettingsView` (`SettingsPage`; four parts: General, the
  masked Tavily key, Personalization, Show Reply Stats, iCloud; Models; Library (`LibraryView`:
  `PackList`, the packs on an iPhone or iPad; on the Mac its ZIM folder; also a paired Mac's); Connections, the Mac and
  Tailscale; the sheet's root lists them with their values, then the build and its expiry, then
  the GPL line, Source Code and Acknowledgements),
  `PersonalizationView`, `Computers/` (Settings › Connections: the paired Mac, or pairing;
  `MacSectionStatus`, a Mac's problem with its one fix),
  `LanternCommands` (the iPad menu bar, `BuildExpiry`), `DebugLaunch` (launch arguments, the e2e).
- `Lantern/Mac` (Catalyst only): `MacServer`, `MacSettings`, `SettingsWindow` (a tab per part in a preference-style toolbar, the native one: on macOS 26+ AppKit puts each tab in its own glass platter; a band and rule under it; pushed pages get "‹ General" back), `MacUpdater`. `MacSupport/` is a bundle loaded at launch for AppKit and Sparkle (`MacSupportAPI`).
- `Bridge/` (Go): runs Splash (one model at a time from its catalog, loopback only) and serves it
  to paired devices on :11443: switching models, explicit downloads, installing Splash with
  Homebrew, and a tsnet node for the tailnet. At most one Splash ever runs on its port, and a
  switch starts the next only once the last (launcher and engine, its whole process group) has
  exited (`procs.go`, Bridge/README.md "One Splash, ever"); `bridge-e2e.sh --fake` proves it. It also runs `lantern-zim` for the library (below). `scripts/mac-bundle.sh` builds both into the Mac app with its LaunchAgent.
- `Packages/ZimKit` (C++): the library's core over our own libzim build (`scripts/fetch-libzim.sh`,
  no mmap), linked into the iPhone and iPad app (the C API, `zimkit.h`) and run on the Mac as
  `lantern-zim`, a helper, newline JSON-RPC over stdio. Its protocol is in
  its README.

## Commands

```sh
scripts/fetch-llama.sh      # pinned llama.cpp xcframework into Vendor/ (gitignored)
scripts/fetch-tailscale.sh  # TailscaleKit (needs Go)
scripts/fetch-libzim.sh all # libzim + Xapian + ICU for the library: macos ios iossim
xcodegen generate           # after changing project.yml or adding files
```

The simulator needs llama.cpp's own `build-xcframework.sh` output in `Vendor/build-apple/` (the
official xcframework has no simulator slice) and runs it on the CPU: use `-model e2b` there.

There are no unit tests. Two end-to-end checks (and `scripts/bridge-e2e.sh [--spawn]` for the
bridge: pairing both ways, streaming, tools, an image and the catalog against a running Splash,
plus a run with a fake Splash and Homebrew: install, download, `update_splash`, switch, and
16 and 24 GB Macs with Inkling's compact variants):

```sh
# 1. The models, through the app's wrapper (Mac CLI). Greedy; prints PASS/FAIL.
cd Packages/LlamaKit && swift build -c release
.build/release/lantern-smoke <model.gguf> [load flags] [--think] [--stop] [--draft <mtp.gguf>]
.build/release/lantern-smoke <model.gguf> [load flags] --state [--retry-first]
.build/release/lantern-smoke <model.gguf> [load flags] --mmproj <mmproj.gguf> --image <file>
.build/release/lantern-smoke <model.gguf> [load flags] --search [--think]   # TAVILY_API_KEY
.build/release/lantern-smoke <model.gguf> --render    # template renders, to compare with the Jinja
# Load flags, as CatalogModel.options: `--lazy --f16`.

# 1b. Can the Gemmas use the library? 92 questions (library-questions.json) through the app's search.
scripts/device-library-eval.sh <folder of the packs' .zim files> [E2B|E4B]

# 2. The app, in this session's own simulator (`simlease`; or E2E_DEVICE=<UDID>): ask, answer, retry, reopen, follow up. Prints E2E PASS/FAIL.
scripts/e2e.sh          # this device's model (E2B files cloned from Models/)
scripts/e2e.sh --mac    # the paired Mac, if that simulator is paired (a new session's isn't)
```

Debug launch arguments (`DebugLaunch.swift`): `-model e2b|e4b`, `-seedChats`,
`-ui welcome|modelpage|settings|general|mac|othermac|pairsheet|personalization|sidebar|sidebarhidden|sidebarstress|sidebarframes|search:<text>|find|chat|chathidden|picker|compare|comparepicker|article|getready|offlinetest|librarypage|keptpage|shelf|shelfarticle|shelves|answermenu|composer|composerstop|newtyping|modelclick|open|ask|pairlink`
(`open -open <title>`, `ask -ask <text> [-mac]`, `pairlink -link <url>`; `article` with `-libraryState ready`, or `-open <title>` for a real one; `shelves` opens every shelf's starting articles in the real library and prints `SHELF PASS|FAIL`: run it when a pack's edition or `LibraryShelf` changes; `modelpage` is Models, `mac` Connections; `pairsheet` (the Mac) opens Connections › Another Mac and presents the pairing sheet for a typed code; `sidebarstress` hides and shows the sidebar 40 times, resizing and changing chats, and prints `STRESS done`;
`sidebarframes` (the Mac) opens a chat, then hides and shows the sidebar once with the title bar's
sidebar button, printing it every 5 ms as `FRAME` lines and ends with `FRAME check PASS|FAIL` (one view, one place ±0.5 pt, opaque), and
`-frameshots <path>` saves the window as drawn mid-animation;
`answermenu` opens and closes the last answer's ⋯ menu and prints `MENU` lines; `composer` types in the message box, `composerstop` shows its Stop),
`-pack <pack or model id> [-packPause|-packCancel|-packWatch] [-packRemove]` (downloads it, or only watches, printing `PACK` lines), `-testflight`, `-initCloudSchema` (Debug; see the iCloud rule), `-e2e [-mac]` (`-mac` picks the Mac for the run), `-pairCode <code> [-pairAt host:port@fingerprint]`.
`-offline` makes Get Ready's test take the device as offline (a simulator can't be).
`-model` picks that Gemma for the run, not stored. The Mac also takes
`-noBridge` (only the window: no helper registered, no iCloud; what an ad hoc signed build needs), `-ui pair`, `-freshMac` (Debug: unregisters the agent and forgets both pairings, as a first launch), `-light`/`-dark` and `-snapshot <path> [-snapshotDelay s]`
(saves the windows and any sheet as PNGs, then quits). Launch the Mac app with
`open -n --stdout <log> <Lantern.app> --args …` (e.g. `-e2e -mac`), not its binary: run
from a shell, the CloudKit store's setup waits forever on RunningBoard.

Releases: write `release-notes/<version>.md` (a few bullets a user cares about), commit, tag
`v<version>`. Both workflows publish the same GitHub release body from it
(`scripts/release-notes.sh`: the DMG and TestFlight links, then What's new), and it's TestFlight's
What to Test and the Mac's update notes.

The Mac release: `.github/workflows/release-mac.yml` (tags `v*`, beside the iOS `release.yml`):
Developer ID archive with the profile from `Tools/app_store_connect_signing.rb prepare-mac`,
`scripts/mac-sign.sh` (inside-out re-sign and checks), notarized with the ASC key, DMG and zip on
`v<version>`, `appcast.xml` on the `appcast` prerelease. Needs the secrets DEVELOPER_ID_CERT_BASE64,
DEVELOPER_ID_CERT_PASSWORD and SPARKLE_PRIVATE_KEY.

## The Mac

- **The same app through Mac Catalyst** with the Mac idiom: NavigationSplitView sidebar with
  its own search field, toolbar in the titlebar, Settings in the app menu (⌘,), the chat's title as the
  window's, Mac-sized type, hover on the answer's controls. Mac-only code is under
  `#if targetEnvironment(macCatalyst)` (Catalyst is `os(iOS)`).
- **The title bar** (`RootView.splitView`, `MacTitleBar`) is an NSToolbar of our own, set on the
  scene: AppKit's sidebar button (`.toggleSidebar`, retargeted to the column visibility) right after
  the window's buttons, the primary sidebar tracking separator, a flexible space, the model button
  (`NSUIViewToolbarItem`; `MacModelItem` keeps its words and opens its menu) and New Chat (AppKit's
  item, 8 pt from the edge, as the user asked). **AppKit's toolbar takes every click in the title
  bar**, so nothing of the chat's can be a button up there (`-ui modelclick`: `CLICK PASS`). Its items never change, so the sidebar button is one
  view in one place through hiding and showing (`-ui sidebarframes`: `FRAME check PASS`). UIKit's
  own toolbar, built from the columns' bars, is rebuilt on every hide and show: its sidebar button
  was two (the sidebar's bar's, then the chat's) and flashed with every click, so the
  columns' bars are hidden and the sidebar draws its search field (`macSearchField`). The window's
  title is set (Window menu, Mission Control) but not drawn; `MacTitleBar.Title` draws it over the
  title bar: sidebar shown, `Chrome.sideInset` from the sidebar's edge; hidden, after the sidebar
  button; moving with the sidebar's spring (`.smooth(duration: 0.34)`, measured). The composer is
  `Chrome.sideInset` (20 pt) from the window's edges. **No toolbar item may turn disabled or enabled**
  (New Chat isn't disabled on the Mac): AppKit swaps its button for an image view and throws
  laying out a constraint to the old one ("Unable to install constraint on view",
  `NSToolbarItemGroupLayoutWrapper`), the 2.1 crash. Check with `-ui sidebarstress`.
- **No model inside the app.** The Mac never runs a Gemma (`ModelStore` does nothing there); every
  chat answers through `Mode.mac`: this Mac's own Splash or another Mac's. Old on-device replies
  stay as history.
- **The bridge, always where it can serve.** On a Mac that can (Apple silicon M3+, macOS 26.4+,
  `MacServer.canServe`) the bridge's LaunchAgent is registered with `SMAppService` at launch,
  always; other Macs register it only once signed in to Tailscale (it's their tailnet node). No
  first-run choice: a fresh Mac opens on a chat whose banner leads to Settings › Models, where
  Install Splash and each model's Download are one click. "Stop Serving" picks no model (Splash
  stops, the bridge stays). Lantern talks to it over `admin.sock`. **A helper from an older Lantern
  is restarted**: launchd keeps a running agent when the app is replaced, so the build stamps
  `LanternBridgeVersion` (from Bridge/bridge.go) and `MacServer` re-registers the agent once a launch
  when `/status`'s version differs (then "Lantern's helper needs a restart", with Restart Helper).
  A Debug build: `LANTERN_DEV_UPSTREAM=none` with `LANTERN_DEV_SPLASH_BIN`/`LANTERN_DEV_BREW_BIN`
  for `scripts/mac-bundle.sh` points the dev bridge at another Splash or brew.
- **Two pairing slots** (`MacPairing.Slot`): `.paired`, another Mac (`engine.mac`), and `.own`,
  this Mac's bridge on 127.0.0.1, which pairs itself (`engine.thisMac`; 2.0's 127.0.0.1 pairing in
  the paired slot moves there at launch). Settings (a window of its own, `SettingsWindow`; the Mac
  build allows a second scene for it), tabs General, Models and Connections: This Mac (Pair a
  Device…, Open Login Items…, Stop Serving), Paired Devices, Another Mac, and Away From Home (Sign
  in with Tailscale).
  Another Mac is reached over the tailnet through the bridge's loopback CONNECT proxy.
- **Secrets are in the Keychain on the Mac too** (the data protection keychain, which works because
  iCloud gives the app a provisioning profile, Developer ID included). Without one (-34018) they
  fall back to 0600 files in `Secrets/`, which move into the Keychain once it works.
- **A Debug build is another app** (`com.merimerimeri.Lantern.dev`, folder `Lantern Dev`, bridge
  "Lantern Dev" on 11444, using the Splash already on :8000), so it never touches the installed
  Lantern. A Release build uses `~/Library/Application Support/Lantern` (the old Mac app's
  `Chats.store` opens as is and syncs). **2.0 replaces Lantern for Mac 1.x** in place (same
  bundle ID, folder and port): a bridge already on its port that's a `lantern-bridge` (1.x's
  child process) is stopped by the new one (`Bridge/port.go`), which keeps its certificate and
  `devices.json`, so paired devices carry on; a Mac that served carries on serving, and 1.x's
  open-at-login is undone (`MacServer.tidyOldApp`).
- **Sparkle**: Check for Updates… in the app menu, automatic checks, `LANTERN_FEED_URL` and
  `LANTERN_UPDATE_KEY` in project.yml; a Debug build has no feed and never checks.

## Rules

- **SwiftUI where it can be, UIKit for the chat.** The transcript and message box are UIKit:
  streaming into a cell without reloading it, selectable answers, following the bottom only while
  the user is there, hardware-keyboard Send and Stop.
- **Never update UI per token.** `Engine.live` (a plain `LiveReply`) collects tokens; the chat
  reads it on a ~15 Hz display link. SwiftData is written when a turn starts and ends and every ~5 s.
- **One generation at a time, owned by `Engine`.** Views never hold the task. Stop cancels it.
- **One pick, every chat.** Settings › Models' pick answers every chat on this device; the
  model button's menu holds only its row (leading there) and the chat's switches.
- **Resolution, never substitution.** The paired Mac with no Mac paired resolves to the default
  Gemma (the first downloaded, else `CatalogModel.recommended`; on a Mac, this Mac). One
  downloaded Gemma never silently stands in for another. Use `answeringMode`, not `mode`, to
  decide where a reply goes.
- **A model not downloaded can't be picked.** Its row has one Download button; a finished
  download never picks itself (the welcome's and Get Ready's do).
- **One model in memory per machine.** `Engine.load` frees another Gemma first; picking a Mac
  unloads the Gemma.
- **A Mac's model is what it serves.** A device never asks a Mac for a model it isn't serving
  (409 `model_changed` re-reads the catalog and answers with the new one, once).
- **The bridge never downloads by serving.** Downloads are explicit (Settings › Models); an
  installed model starts offline, a model not downloaded leaves Splash idle.
- **Reply stats are opt-in** (Settings › General › Show Reply Stats, `Engine.showStatsKey`): tokens,
  tok/s, time and context from `ReplyMetrics`, appended to the footnote when drawn, never stored in it.
- **Per-model settings live in `CatalogModel`.** E2B/E4B: lazy embeddings, F16 cache. Files of
  retired models are deleted at launch (never in a `-model` or `-e2e` run); nothing else is
  deleted but by Remove Download.
- **llama.cpp is pinned** in `scripts/fetch-llama.sh`. Before moving the pin or touching
  `LlamaModel.run`/`reuse`, run the smoke test on each Gemma (`--state`, `--think --stop`, with
  `--draft`).
- **Chat templates are hand-written** (`ChatTemplate.swift`); check with `--render`.
- **A model that can't rewind is only appended to, restored or cleared** (`canRewind`: hybrids); history passed back must be byte-identical to what was streamed.
- **Going back means restoring.** Each clean turn end is saved to
  `Caches/kv/<Conversation.stateID>/<model id>`; reopening, Retry, a message after Stop and a new
  chat start from a saved state. All of it is in `LlamaModel`; `Engine` only passes the directory.
  Model ids name these folders, so they never change.
- **The system prompt is frozen per chat** (`Conversation.systemPrompt`, date included): it's the
  start of every cache. A question sent on a later day gets a stored `dateNote` instead.
  Personalization's instructions apply to new chats only.
- **A user turn is rendered from stored fields only** (`StoredMessage.chatMessage`): date note,
  files as `<file name="…">…</file>`, then the text; images in `ChatMessage.images`. Never derive
  it again from the date, settings or files.
- **Think First and Search the Web are per chat** (`Conversation.thinking`, `.webSearch`), set in
  the model picker; new chats start with the last choices (`ChatDefaults`). Settings holds only
  the Tavily key (Keychain). Without a key the picker's search row leads to Settings.
- **Web search** (`WebSearcher`, at most 3 per reply; a failed search never fails the reply). For
  Gemma the tool is declared in the system turn (`Engine.systemMessage`, from the chat's flag and
  the key), so flipping it makes the next reply read the chat again; the Mac is offered it per
  request. Searches are stored on the reply (`StoredMessage.searches`) and rendered back from
  those fields byte for byte, `topic` exactly as the model wrote it (`news` for anything recent).
- **The library on this device** (iPhone and iPad, for its Gemma): Settings › Library downloads packs
  from Kiwix (`LibraryPack.all`), checked by SHA-256, kept out of backups; nothing downloads by
  itself. Gemma has one tool, `search_library`, and at most two searches a reply; the result *is* what it
  reads: `Library::passages` picks up to three articles and their most telling passages, by the
  query, the question and the one before, to fit the 8,192-token context. A small model can't be
  trusted to open articles or read long ones, so nothing is asked of it. Whether it searches is
  decided by the odds of its first token (`LlamaModel.lookupOdds`), not left to sampling. The lookup is stored
  with `passages` set and rendered back like any other. The sidebar's search finds articles too.
  After any change to it: `scripts/device-library-eval.sh`.
- **Get Ready** (`Readiness`; iPhone and iPad): three questions, then `ModelStore` and `LibraryStore`
  download what they call for, on Wi‑Fi only, and the page says what's here, arriving or stopped. The
  answers change the size and Read These First, never a prompt. The model it downloads is picked when it
  arrives, unless a Mac answers. Try It Offline counts only an answer from this device with no
  connection from start to end. It's the one place that speaks of outages; nothing of it on the new
  chat's page.
- **Kept** is a date on the exact answer (`StoredMessage.kept`, `ReplyVersion.kept`), so it stays with
  that version through Try Again and Compare, and syncs with the chat. `Conversation.pinned` says a chat
  has one, so listing them doesn't read every chat. It never reaches the model. Articles are kept per
  device (`KeptArticles`, UserDefaults), as each has its own library.
- **US guides and US words first** where there's a choice ("Acetaminophen (paracetamol)").
- **The library on a Mac** (2.2): Settings › Library picks a folder of ZIM files on the
  serving Mac; the bridge runs `lantern-zim` on it (one archive per `Name`, newest; the folder is
  only ever read) and serves `/lantern/v1/library/search|read`. The Mac's models are offered
  `search_library` and `read_article` per request when the chat's Search Your Library is on
  (`Conversation.librarySearch`, new chats take `ChatDefaults.library`, on once a folder is
  chosen) and the catalog's library is ready. A search sends the
  question too and gets passages back, as on a device (`macPassageLength`; bridge 0.5.0 on, an older
  one gives plain excerpts), and the model may still read an article. Lookups are stored on the reply
  (`StoredMessage.lookups`) and rendered back byte for byte (`LibraryLookup.modelText`), after the
  reply's searches. Checks: `bridge-e2e.sh --fake` (stand-in helper), `--library [folder]` (the
  real one), and `scripts/library-eval.py` (do the models reach for the right tool; 12/12 on
  Inkling and Qwen 4 at 2.2).
- **Lantern is free software** (GPL-3.0-or-later, because libzim and Xapian are GPL and gVisor is
  Apache-2.0). Every first-party source carries the SPDX line; `THIRD_PARTY_NOTICES.md` lists
  everything bundled and ships in the app (Settings › Acknowledgements). Regenerate it when a pin
  moves, and keep the release body's Source section.
- **Images** go through the model's projector, loaded only when a chat has one; each is encoded
  once. The Mac gets `image_url` data URLs if its model lists `vision`.
- **Leaving the app** stops an on-device reply ("Stopped when you left Lantern") and unloads the
  model after saving its state; a Mac reply gets the few seconds iOS allows. No notifications.
- **Comparing** is a second answer to the last question (`Engine.compare`): A stays, only B runs,
  on any model that can answer now as a one-off override (the pick never changes); both sit in the
  reply's `versions` with a shared `compareID`. B may be the same model with thinking the other
  way. Continue With only shows that answer and sets thinking. A B with nothing to show undoes the pair.
- **The chats sync through iCloud** (`ChatStore`: SwiftData's CloudKit mirror, private database,
  `iCloud.com.merimerimeri.Lantern`, the same on iOS and the Mac). The store is each platform's
  existing one, so chats already in it upload on the first sync. CloudKit's rules hold: every
  property defaulted, no unique constraints, no relationships. Without an iCloud account it's a
  local store and Settings says so; a build without the entitlement opens it without CloudKit.
  Saved model states stay in Caches. Streaming replies sync with the ~5 s saves (accepted).
  TestFlight and Developer ID builds use CloudKit's **Production** environment, where nothing is
  created on the fly: after any stored-property change, run a Debug Mac build with `-initCloudSchema`
  (writes the schema to Development, prints `SCHEMA PASS`) and Deploy Schema Changes in the CloudKit
  Console before shipping, or every upload fails ("Cannot create new type CD_Conversation in
  production schema"). `SyncStatus` shows a failed sync in Settings › General and prints CloudKit's
  per-record errors.
- **Stored data changes are additive** (`Conversation`, `StoredMessage`, `ReplyMetrics`: new
  properties with defaults; unused ones stay, like `pinned` and the old timings). Never name a
  stored property after an NSManagedObject key (`updated`, `deleted`…).
- **`Conversation.stateID` never changes** once set.
- **The system prompt is neutral**: no disaster framing in the prompt, or in copy outside Get Ready.
- **Offline first.** Nothing may need the network to launch or to open an existing chat.
- **The only `lantern://` link is `pair`** (`PairOffer`), from the Mac's QR code. One opened from
  outside the app asks first (`PairingSheet.asksFirst`): anyone can make one.
- **Answers open only web, mail and phone links** (`Markdown.opens`), found addresses aside.
- **The amber accent takes black text** (`ProminentLabel`): white on it is about 2.3:1.
- Distributed by TestFlight with a monthly rebuild; a build stops launching 90 days after upload
  and Settings shows the date (`LanternBuildDate`, stamped at build time). CI signs the one target
  with `Lantern App Store <cert id>`, passed as `LANTERN_APP_PROFILE`; the Mac with `Lantern
  Developer ID <cert id>` (`MAC_CATALYST_APP_DIRECT`) as `LANTERN_MAC_PROFILE`. Both need the
  bundle ID's iCloud container, which the ASC API can't assign (the portal or Xcode does, once);
  a profile without it is deleted and made again. MARKETING_VERSION is 2.0.0; CI sets it from
  the tag and the build number from the run (the Mac's above the published appcast's).

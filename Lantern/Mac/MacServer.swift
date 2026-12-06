// SPDX-License-Identifier: GPL-3.0-or-later

#if targetEnvironment(macCatalyst)
import Foundation
import Observation
import ServiceManagement

/// This Mac's bridge: its LaunchAgent, its Splash and models, pairing devices, its tailnet node,
/// and this Mac's own pairing with it (`MacPairing.Slot.own`).
///
/// The bridge (`lantern-bridge`, in the app's Contents/MacOS) isn't a child of the app: launchd
/// runs it from the agent in Contents/Library/LaunchAgents, registered here with `SMAppService`,
/// so it serves at login and while Lantern is closed. It runs Splash (one model at a time, from
/// its catalog), keeps it running and stops it with itself (Bridge/README.md). Lantern talks to it
/// over its admin socket, and this Mac's chats reach it like any device's: paired, on 127.0.0.1,
/// its certificate pinned (`MacLink(slot: .own)`).
///
/// A Mac that can serve (Apple silicon M3+, macOS 26.4+) registers the agent at launch, always.
/// Another Mac only once it has signed in to Tailscale: its bridge is then just its tailnet node.
@Observable
final class MacServer {
    static let shared = MacServer()

    enum State: Equatable {
        case off
        case starting
        case running
        /// Turned off in System Settings › Login Items: only the user can turn it back on.
        case needsApproval
        case failed(String)
    }

    /// What the bridge says about itself (`GET /status` on its admin socket, snake case).
    struct Status: Decodable, Equatable {
        var name: String
        var version: String?
        var port: Int
        var fingerprint: String
        var splash: Splash?
        var devices: [PairedDevice]
        var catalog: BridgeAPI.Catalog?
        /// This Mac's library, with its folder's `path` and each source's `file` (bridge 0.4.0 on).
        var library: BridgeAPI.Catalog.Library?
        var tailnet: TailnetStatus?
        /// The tailnet CONNECT proxy, while the node is connected.
        var proxy: Proxy?
        var pairingCodeExpires: Date?
    }

    /// Splash, as the bridge runs it (the catalog has its state too).
    struct Splash: Decodable, Equatable {
        var state: String
        var message: String?
        var version: String?
        var model: String?
        var drafter: Drafter?
    }

    /// The drafter's work on the last reply.
    struct Drafter: Decodable, Equatable {
        var acceptRate: Double?
        var tokensPerStep: Double?
        var tokensPerSecond: Double?
    }

    /// The bridge's tailnet node.
    struct TailnetStatus: Decodable, Equatable {
        /// signed_out, starting, needs_login, connected or failed.
        var state: String
        var authUrl: String?
        var message: String?
        var host: String?
        var account: String?
        var address: String?
    }

    struct Proxy: Decodable, Equatable {
        var port: Int
        var token: String
    }

    struct Code: Decodable, Equatable {
        /// "ABCD-EFGH".
        var code: String
        var expires: Date
    }

    struct PairedDevice: Decodable, Equatable, Identifiable {
        var id: String
        var name: String
        var paired: Date
        var lastSeen: Date?
    }

    struct Pairing: Decodable, Equatable {
        var link: String
        var expires: Date
    }

    private(set) var state = State.off
    private(set) var status: Status?
    /// The bridge answering isn't the one in this app: one from an older Lantern, still running
    /// (launchd doesn't restart an agent when the app is replaced). It's restarted once a launch;
    /// if it still is, Settings says so, with Restart Helper.
    private(set) var isOutdated = false
    @ObservationIgnored private var restartedHelper = false

    /// The version of the bridge in this app (Info.plist's `LanternBridgeVersion`, stamped at build
    /// time from Bridge/bridge.go).
    static let bundledBridgeVersion = Bundle.main.object(forInfoDictionaryKey: "LanternBridgeVersion") as? String
    /// The iPhones, iPads and Macs paired with this Mac (not Lantern itself).
    var devices: [PairedDevice] { status?.devices.filter { $0.name != Self.ownDeviceName } ?? [] }

    /// The name the bridge lists this app under.
    private static let ownDeviceName = "Lantern on This Mac"
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var connecting = false
    @ObservationIgnored private weak var link: MacLink?
    /// The paired Mac: checked again once the tailnet's proxy can reach it.
    @ObservationIgnored private weak var paired: MacLink?

    private static var agent: SMAppService {
        SMAppService.agent(plistName: "\(Bundle.main.bundleIdentifier ?? "com.merimerimeri.Lantern").bridge.plist")
    }

    /// The bridge's folder: its certificate, paired devices and admin socket.
    nonisolated static var folder: URL { Folders.support.appending(path: "Bridge", directoryHint: .isDirectory) }

    // MARK: - Which Macs can serve

    /// The M in "Apple M3 Max"; nil on an Intel Mac.
    static let chipGeneration: Int? = {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0)
        let brand = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return brand.firstMatch(of: /Apple M(\d+)/).flatMap { Int($0.output.1) }
    }()

    /// Splash needs Apple silicon from the M3 on and macOS 26.4.
    static let canServe: Bool = {
        guard let chip = chipGeneration, chip >= 3 else { return false }
        if #available(macCatalyst 26.4, *) { return true }
        return false
    }()

    /// Why this Mac can't run models.
    static var whyNot: String? {
        if canServe { return nil }
        guard let chip = chipGeneration, chip >= 3 else { return "Running models needs a Mac with an M3 chip or later." }
        return "Running models needs macOS 26.4 or later."
    }

    // MARK: - Launch

    /// 2.0 paired this Mac's chats with its own bridge in the paired slot (127.0.0.1): that's the
    /// own slot now, so the paired slot is free for another Mac. Before the links read their slots.
    static func moveOwnPairing() {
        let defaults = UserDefaults.standard
        // 2.0 asked a Mac to serve or be a client. One that chose client never ran the bridge:
        // now that every capable Mac runs it, it starts serving nothing until a model is picked.
        if defaults.string(forKey: "mac.role") == "client" { startWithNoModel() }
        defaults.removeObject(forKey: "mac.role")
        guard let lan = defaults.string(forKey: MacLink.lanKey), lan.hasPrefix("127.0.0.1") else { return }
        MacPairing.movePairedToOwn()
        let own = MacLink.Keys.of(.own)
        defaults.set(lan, forKey: own.lan)
        if let model = defaults.string(forKey: MacLink.modelKey) { defaults.set(model, forKey: own.model) }
        for key in [MacLink.lanKey, MacLink.tailnetKey, MacLink.modelKey, MacLink.computerNameKey, "mac.knownModels"] {
            defaults.set("", forKey: key)  // empty, not removed: no default Mac either
        }
        defaults.removeObject(forKey: "mac.knownModels")
    }

    /// Writes `"model": ""` to the bridge's settings.json (read as it starts), so the bridge
    /// registered next starts no model. Its other settings are kept.
    private static func startWithNoModel() {
        prepareDevFolder()
        let url = folder.appending(path: "settings.json")
        var settings = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        settings["model"] = ""
        guard let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// At launch: a Mac that can serve starts its bridge (likely running already, since login), as
    /// does one signed in to Tailscale; any other makes sure no agent of Lantern's is left registered.
    func resume(_ engine: Engine) {
        guard let own = engine.thisMac else { return }
        link = own
        paired = engine.mac
        #if DEBUG
        // `-freshMac`: as on a Mac Lantern has never run on (with its folder and defaults cleared
        // first): no agent registered, no pairings in the Keychain.
        if DebugLaunch.arguments.contains("-freshMac") {
            setvbuf(stdout, nil, _IOLBF, 0)
            Task {
                try? await Self.agent.unregister()
                MacPairing.forget(.own)
                MacPairing.forget(.paired)
                own.removeComputer()
                engine.mac.removeComputer()
                print("FRESH: agent \(Self.agent.status.rawValue), own paired \(MacPairing.isPaired(.own)), paired \(MacPairing.isPaired(.paired))")
                start(own)
            }
            return
        }
        #endif
        if Self.canServe || Tailnet.wantsSignIn {
            start(own)
        } else {
            unregisterIfNeeded()
        }
        Self.tidyOldApp()
    }

    /// Set by Lantern for Mac before 2.0 (the same app, in the same place) when it made itself
    /// open at login, to keep its bridge running.
    private static let oldLoginKey = "setUpOpenAtLogin"

    /// What Lantern for Mac before 2.0 left behind. It opened at login to run its bridge as a child
    /// process; 2.0's bridge has a LaunchAgent, so the app no longer opens at login. (Its bridge,
    /// still running, gives up the port to the new one: Bridge/port.go. Its certificate and paired
    /// devices are in the same folder, so paired iPhones and iPads carry on.)
    private static func tidyOldApp() {
        guard UserDefaults.standard.object(forKey: oldLoginKey) != nil else { return }
        UserDefaults.standard.removeObject(forKey: oldLoginKey)
        if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
    }

    /// Registers the agent if it isn't, then follows the bridge and keeps this Mac's chats
    /// connected to it. Safe to call again.
    func start(_ link: MacLink) {
        self.link = link
        guard poller == nil else { return }
        state = .starting
        Self.prepareDevFolder()
        register()
        poller = Task {
            while !Task.isCancelled {
                await refresh()
                await connect(link)
                try? await Task.sleep(for: .seconds(status == nil ? 2 : 4))
            }
        }
    }

    /// A Mac that doesn't serve leaves nothing registered (it may have served before).
    func unregisterIfNeeded() {
        let agent = Self.agent
        guard agent.status == .enabled || agent.status == .requiresApproval else { return }
        Task { try? await agent.unregister() }
    }

    private func register() {
        let agent = Self.agent
        guard agent.status != .enabled else { return }
        do {
            try agent.register()
        } catch {
            state = agent.status == .requiresApproval ? .needsApproval
                : .failed("Lantern couldn't start its helper: \(error.localizedDescription)")
        }
    }

    /// Starts the helper again from this app: its agent unregistered (launchd stops the bridge,
    /// and Splash with it) and registered again, so launchd runs the bridge in this app with this
    /// app's agent. A bridge that isn't the agent's (Lantern for Mac 1.x's) is stopped by the new
    /// one as it takes the port (Bridge/port.go).
    func restartHelper() async {
        status = nil
        isOutdated = false
        state = .starting
        try? await Self.agent.unregister()
        register()
    }

    /// Opens Login Items, where the agent is allowed again.
    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    func refresh() async {
        do {
            let fresh = try await AdminSocket.decode(Status.self, "GET", "/status")
            let outdated = Self.bundledBridgeVersion.map { !$0.isEmpty && fresh.version != $0 } ?? false
            if outdated, !restartedHelper {
                restartedHelper = true
                return await restartHelper()
            }
            if isOutdated != outdated { isOutdated = outdated }
            if fresh != status { status = fresh }
            if state != .running { state = .running }
            let hadProxy = Tailnet.shared.session != nil
            Tailnet.shared.update(fromBridge: fresh.tailnet, proxy: fresh.proxy)
            if !hadProxy, Tailnet.shared.session != nil, let paired, paired.isConfigured {
                Task { await paired.resolve() }  // it may have been checked without the tailnet
            }
            if let catalog = fresh.catalog, let link, link.isConfigured, link.catalog != catalog, link.route.host != nil {
                link.apply(MacLink.served(catalog))
            }
        } catch {
            status = nil
            let agent = Self.agent.status
            if agent == .requiresApproval {
                state = .needsApproval
            } else if agent == .enabled {
                if state == .running { state = .starting }  // launchd starts it again
            } else if Self.canServe || Tailnet.wantsSignIn {
                register()
            }
        }
    }

    /// A Debug build's bridge keeps to its own port and name, beside the installed Lantern's. (Its
    /// agent also uses the Splash already running on :8000 rather than starting one: mac-bundle.sh.)
    private static func prepareDevFolder() {
        guard Folders.isDevBuild else { return }
        let settings = folder.appending(path: "settings.json")
        guard !FileManager.default.fileExists(atPath: settings.path) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data(#"{"name": "Lantern Dev", "port": 11444, "splashPort": 11481}"#.utf8).write(to: settings)
    }

    // MARK: - This Mac's own chats

    /// Pairs Lantern with its own bridge if it isn't (first run, a new certificate, or the
    /// pairing removed), in the own slot, and points that link at it.
    private func connect(_ link: MacLink) async {
        guard let status, !connecting else { return }
        connecting = true
        defer { connecting = false }
        let host = "127.0.0.1:\(status.port)"
        let samePin = MacPairing.current(.own)?.pin.hex == status.fingerprint.lowercased()
        let listed = status.devices.contains { $0.name == Self.ownDeviceName }
        if !(samePin && listed) {
            guard let pairing = try? await newPairing(),
                  var parts = URLComponents(string: pairing.link) else { return }
            // Only the loopback address: the bridge is on this Mac.
            parts.queryItems = (parts.queryItems ?? []).filter { $0.name != "addr" } + [URLQueryItem(name: "addr", value: host)]
            guard let url = parts.url, let offer = PairOffer(url: url),
                  (try? await MacPairing.pair(offer, device: Self.ownDeviceName, slot: .own)) != nil else { return }
            // Earlier pairings of this app are of no use any more.
            for old in status.devices where old.name == Self.ownDeviceName { await remove(old) }
        } else if link.lanHost == host, link.route.host != nil {
            return  // connected already
        }
        if link.lanHost != host { link.configure(name: "This Mac", lan: host, tailnet: "") }
        await link.resolve()
    }

    // MARK: - Devices

    /// A one-time code for a device to pair with, as a `lantern://pair` link.
    func newPairing() async throws -> Pairing {
        try await AdminSocket.decode(Pairing.self, "POST", "/pairing")
    }

    /// A code to type on the device instead (`ABCD-EFGH`), replacing any shown before.
    func newCode() async throws -> Code {
        try await AdminSocket.decode(Code.self, "POST", "/pairing/code")
    }

    func remove(_ device: PairedDevice) async {
        _ = try? await AdminSocket.request("DELETE", "/devices/\(device.id)")
        await refresh()
    }

    // MARK: - Splash, models and Tailscale

    /// Installs Splash with Homebrew, or updates it. Progress comes as the catalog's Splash state.
    func installSplash() async throws {
        try await post("/splash/install")
    }

    /// Tries starting Splash again now, rather than after the bridge's backoff.
    func restartSplash() async {
        _ = try? await AdminSocket.request("POST", "/splash/restart")
        await refresh()
    }

    /// Stops serving: no model is picked (Splash stops; the bridge stays, for pairing and the tailnet).
    func stopServing() async throws {
        try await post("/models/select", body: try JSONEncoder().encode(["id": ""]))
    }

    /// Starts the bridge's tailnet sign-in (starting the bridge first on a Mac that doesn't serve).
    /// The page to approve it on arrives as `Tailnet.State.needsLogin`.
    func tailnetLogin() async throws {
        if poller == nil, let link { start(link) }
        for _ in 0..<20 where status == nil {
            try await Task.sleep(for: .milliseconds(500))
            await refresh()
        }
        try await post("/tailnet/login")
    }

    /// Signs the bridge's node out. On a Mac that can't serve the bridge ran only for it: it stops
    /// (the poller first, so it doesn't register the agent again).
    func tailnetLogout() async {
        _ = try? await AdminSocket.request("POST", "/tailnet/logout")
        guard !Self.canServe else { return await refresh() }
        poller?.cancel()
        poller = nil
        status = nil
        state = .off
        unregisterIfNeeded()
    }

    // MARK: - The library

    /// Picks the folder of ZIM files the bridge's library reads (its path: the app isn't
    /// sandboxed, and the bridge is the one that reads it, also while Lantern is closed). The
    /// bridge saves it and opens it; what it found comes as `status.library`. An empty path stops
    /// the library and forgets the folder.
    func setLibraryFolder(_ path: String) async throws {
        try await post("/library/folder", method: "PUT", body: try JSONEncoder().encode(["path": path]))
    }

    /// Opens the library again now (Try Again, after it failed).
    func restartLibrary() async {
        _ = try? await AdminSocket.request("POST", "/library/restart")
        await refresh()
    }

    private func post(_ path: String, method: String = "POST", body: Data = Data()) async throws {
        let (code, data) = try await AdminSocket.request(method, path, body: body)
        guard code < 300 else {
            let error = try? JSONDecoder().decode(BridgeAPI.ErrorBody.self, from: data)
            if error?.code == "no_homebrew" { throw AdminSocket.Failure(status: code, message: "Homebrew isn't installed.") }
            throw AdminSocket.Failure(status: code, message: error?.message)
        }
        await refresh()
    }
}

/// HTTP/1.0 over the bridge's admin socket (`admin.sock` in its folder): one request per
/// connection, the answer read to the end.
nonisolated enum AdminSocket {
    struct Failure: LocalizedError {
        let status: Int
        var message: String?
        var errorDescription: String? { message ?? "The bridge answered with HTTP \(status)." }
    }

    static func decode<T: Decodable>(_ type: T.Type, _ method: String, _ path: String) async throws -> T {
        let (code, data) = try await request(method, path)
        guard code < 300 else { throw Failure(status: code) }
        let decoder = BridgeAPI.decoder
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: text) ?? .distantPast  // Go's zero time: never
        }
        return try decoder.decode(T.self, from: data)
    }

    static func request(_ method: String, _ path: String, body: Data = Data()) async throws -> (Int, Data) {
        let socketPath = MacServer.folder.appending(path: "admin.sock").path
        return try await Task.detached {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.ENOTSOCK) }
            defer { close(fd) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            guard socketPath.utf8.count < capacity else { throw POSIXError(.ENAMETOOLONG) }
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                raw.copyBytes(from: socketPath.utf8)
                raw[socketPath.utf8.count] = 0
            }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard connected == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED) }
            var timeout = timeval(tv_sec: 20, tv_usec: 0)  // /tailnet/login waits up to 15 s
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var message = Data("\(method) \(path) HTTP/1.0\r\nHost: bridge\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
            message.append(body)
            let sent = message.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard sent == message.count else { throw POSIXError(.EIO) }
            var response = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n <= 0 { break }
                response.append(buffer, count: n)
            }
            guard let split = response.range(of: Data("\r\n\r\n".utf8)) else { throw POSIXError(.EBADMSG) }
            let head = String(decoding: response[..<split.lowerBound], as: UTF8.self)
            let code = head.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
            return (code, Data(response[split.upperBound...]))
        }.value
    }
}
#endif

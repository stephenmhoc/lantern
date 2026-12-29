// SPDX-License-Identifier: GPL-3.0-or-later

#if !targetEnvironment(macCatalyst)
import Foundation
import Observation

/// Get Ready: what an iPhone or iPad needs to answer with no connection, chosen by three questions
/// (`Answers`), and how much of it is here. It downloads nothing of its own: the model is
/// `ModelStore`'s and the guides `LibraryStore`'s, as in Settings, started together and on Wi‑Fi only.
@Observable
final class Readiness {
    static let shared = Readiness()

    /// Who's at home, as far as it changes what's worth reading.
    enum Home: String, Codable, CaseIterable {
        case children, baby, older, pets, medicine

        var title: String {
            switch self {
            case .children: "Children"
            case .baby: "A Baby"
            case .older: "Older People"
            case .pets: "Pets"
            case .medicine: "Daily Medicine"
            }
        }
    }

    enum Hazard: String, Codable, CaseIterable {
        case power, tornado, hurricane, flood, winter, heat, earthquake, wildfire

        var title: String {
            switch self {
            case .power: "Power Outages"
            case .tornado: "Tornadoes"
            case .hurricane: "Hurricanes"
            case .flood: "Floods"
            case .winter: "Winter Storms"
            case .heat: "Extreme Heat"
            case .earthquake: "Earthquakes"
            case .wildfire: "Wildfires"
            }
        }
    }

    enum Room: String, Codable, CaseIterable {
        case essentials, recommended, everything

        var title: String {
            switch self {
            case .essentials: "Essentials"
            case .recommended: "Recommended"
            case .everything: "Everything"
            }
        }
    }

    struct Answers: Codable, Equatable {
        var home: Set<Home> = []
        var hazards: Set<Hazard> = []
        var room = Room.recommended
    }

    /// Nil until Get Ready has been used.
    private(set) var answers: Answers? { didSet { save(answers, Self.answersKey) } }

    /// The last answer that came with no connection, and which model wrote it.
    struct Test: Codable, Equatable { var date: Date, model: String }
    private var lastTest: Test? { didSet { save(lastTest, Self.testKey) } }

    /// The test, while it still says something: its model is here, and answers when this device does.
    var test: Test? {
        guard let lastTest, lastTest.model == answering?.id else { return nil }
        return lastTest
    }

    /// The Gemma here that answers, or would with the Mac out of reach. Nil if the one picked isn't here.
    var answering: CatalogModel? { models.isDownloaded(models.model) ? models.model : nil }
    /// Whether chats go to a Mac now: with no connection, someone has to switch.
    var macAnswers: Bool { ModelSelection.shared.mode == .mac }

    private static let answersKey = "ready.answers", testKey = "ready.test", pickKey = "ready.pick"
    @ObservationIgnored private let models = ModelStore.shared
    @ObservationIgnored private let library = LibraryStore.shared
    @ObservationIgnored private let downloads = Downloads.shared

    private init() {
        func load<T: Decodable>(_ key: String) -> T? {
            UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        answers = load(Self.answersKey)
        lastTest = load(Self.testKey)
    }

    private func save(_ value: (some Encodable)?, _ key: String) {
        UserDefaults.standard.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }

    // MARK: - What it takes

    /// One line of the ready page: the model, or the guides on a subject.
    struct Part: Identifiable {
        let title: String
        let symbol: String
        var model: CatalogModel?
        var packs: [LibraryPack] = []
        var id: String { title }
        var names: String { model?.name ?? packs.map(\.title).formatted(.list(type: .and)) }
    }

    /// Recommended is Essentials with the better model, so only where there is one.
    var rooms: [Room] { models.offered.count > 1 ? Room.allCases : [.essentials, .everything] }

    func parts(_ room: Room) -> [Part] {
        // Essentials takes a Gemma that's already here before it downloads the smallest.
        let model = room == .essentials
            ? answering ?? models.offered.first(where: models.isDownloaded) ?? models.offered.last ?? .recommended : .recommended
        func packs(_ ids: String...) -> [LibraryPack] { ids.compactMap { id in LibraryPack.all.first { $0.id == id } } }
        var parts = [Part(title: "Answers Offline", symbol: "flame", model: model),
                     Part(title: "Health and Medicines", symbol: "cross.case", packs: packs("wikipedia_en_medicine", "nhs.uk_en_medicines")),
                     Part(title: "Storms and Travel", symbol: "cloud.bolt", packs: packs("wikivoyage_en_all"))]
        if room == .everything { parts.append(Part(title: "Everyday Knowledge", symbol: "globe", packs: packs("wikipedia_en-simple_all"))) }
        return parts
    }

    func bytes(_ part: Part) -> Int64 {
        part.model?.bytes ?? part.packs.reduce(0) { $0 + library.bytes(of: $1) }
    }

    /// What's still to arrive.
    func remaining(_ part: Part) -> Int64 {
        if let model = part.model { return Int64(Double(model.bytes) * (1 - fraction(models.state(of: model)))) }
        return part.packs.reduce(0) { $0 + Int64(Double(library.bytes(of: $1)) * (1 - fraction(library.state(of: $1)))) }
    }

    func size(_ room: Room) -> Int64 { parts(room).reduce(0) { $0 + bytes($1) } }
    func remaining(_ room: Room) -> Int64 { parts(room).reduce(0) { $0 + remaining($1) } }
    /// Whether what's missing fits, with a gigabyte and a half to spare (each download checks too,
    /// but not for the others).
    func fits(_ room: Room, free: Int64) -> Bool { remaining(room) == 0 || short(room, free: free) == 0 }

    func short(_ room: Room, free: Int64) -> Int64 { max(0, remaining(room) + 1_500_000_000 - free) }

    private func fraction(_ state: ModelStore.State) -> Double {
        switch state {
        case .ready: 1
        case .downloading(let f), .paused(let f): f
        case .missing, .failed: 0
        }
    }

    private func fraction(_ state: LibraryStore.State) -> Double {
        switch state {
        case .ready, .checking: 1
        case .downloading(let f), .waitingForWiFi(let f), .paused(let f): f
        case .missing, .finding, .failed: 0
        }
    }

    // MARK: - Where it is

    enum Progress: Equatable {
        case ready
        /// `note`: what it's doing, when that isn't downloading.
        case arriving(Double, note: String? = nil)
        /// It won't go on by itself: why, in a few words, and what the button says.
        case stopped(String, fix: String)
    }

    static let waiting = "Waiting for Wi‑Fi"

    func isHere(_ room: Room) -> Bool { parts(room).allSatisfy { progress($0) == .ready } }

    /// What's part-way already and may use cellular data, as it was allowed when it was started.
    func mayUseCellular(_ room: Room) -> [String] {
        parts(room).flatMap { part in
            part.packs.filter(library.mayUseCellular).map(\.title)
                + (part.model.map { model in model.files.contains { downloads.mayUseCellular($0.filename) } ? [model.name] : [] } ?? [])
        }
    }

    func progress(_ part: Part) -> Progress {
        let done = 1 - Double(remaining(part)) / Double(max(1, bytes(part)))
        if let model = part.model {
            switch models.state(of: model) {
            case .ready:
                // Another Gemma is picked, and gone: nothing would answer.
                return answering == nil ? .stopped("\(models.model.name) is picked, but isn't here", fix: "Use This") : .ready
            case .missing where !downloads.isKnown: return .arriving(0, note: "Starting…")  // just launched
            case .downloading: return .arriving(done, note: models.waitsForWiFi(model) ? Self.waiting : nil)
            case .paused: return .stopped("Paused", fix: "Resume")
            case .failed(let why): return .stopped(why, fix: "Try Again")
            case .missing: return .stopped("Not downloaded", fix: "Download")
            }
        }
        let states = part.packs.map { library.state(of: $0) }
        if states.allSatisfy({ $0 == .ready }) { return .ready }
        for case .failed(let why) in states { return .stopped(why, fix: "Try Again") }
        for case .paused in states { return .stopped("Paused", fix: "Resume") }
        if states.contains(.missing) { return .stopped("Not downloaded", fix: "Download") }
        let waiting = states.contains { if case .waitingForWiFi = $0 { true } else { false } }
        if waiting { return .arriving(done, note: Self.waiting) }
        if states.contains(where: { if case .downloading = $0 { true } else { false } }) { return .arriving(done) }
        return .arriving(done, note: states.contains(.checking) ? "Checking…" : "Starting…")
    }

    /// All of it: nil until the questions have been answered.
    var overall: Progress? {
        guard let room = answers?.room else { return nil }
        let parts = parts(room), all = parts.map { progress($0) }
        if let stopped = all.first(where: { if case .stopped = $0 { true } else { false } }) { return stopped }
        if all.allSatisfy({ $0 == .ready }) { return .ready }
        let done = 1 - Double(remaining(room)) / Double(max(1, size(room)))
        return .arriving(min(done, 0.99), note: all.contains { if case .arriving(_, Self.waiting?) = $0 { true } else { false } } ? Self.waiting : nil)
    }

    // MARK: - Getting it

    func start(_ new: Answers) {
        let dropped = dropped(by: new.room)
        answers = new
        dropped.models.forEach(models.cancelDownload)
        dropped.packs.forEach(library.cancel)
        parts(new.room).forEach(get)
    }

    /// What the last answers called for that hasn't arrived, and `room` doesn't: it stops.
    func dropped(by room: Room) -> (models: [CatalogModel], packs: [LibraryPack]) {
        guard let old = answers?.room else { return ([], []) }
        let before = parts(old), after = parts(room)
        return (before.compactMap(\.model).filter { model in
            !after.contains { $0.model == model } && ![.ready, .missing].contains(models.state(of: model))
        }, before.flatMap(\.packs).filter { pack in
            !after.contains { $0.packs.contains(pack) } && ![.ready, .missing].contains(library.state(of: pack)) && library.files[pack.id] == nil
        })
    }

    /// Starts, or carries on with, what's missing of one part, on Wi‑Fi.
    func get(_ part: Part) {
        if let model = part.model, !models.isDownloaded(model) {
            // It was asked for to answer with, so it's picked once it's here, unless a Mac answers.
            if case .device = ModelSelection.shared.resolved { UserDefaults.standard.set(model.id, forKey: Self.pickKey) }
            if case .downloading = models.state(of: model) {} else { models.download(model, cellular: false) }
        } else if let model = part.model, answering == nil {
            ModelSelection.shared.select(.device(model.id))
        }
        for pack in part.packs {
            switch library.state(of: pack) {
            case .missing, .paused, .failed: library.download(pack, cellular: false)
            default: break
            }
        }
    }

    /// `ModelStore`, when a file has arrived: picks the model `get` asked for.
    func modelArrived() {
        guard let id = UserDefaults.standard.string(forKey: Self.pickKey), let model = CatalogModel.with(id: id),
              models.isDownloaded(model) else { return }
        forgetPick(model)
        if case .device = ModelSelection.shared.resolved { ModelSelection.shared.select(.device(id)) }
    }

    /// Its download was given up on, or it was picked: getting it again some other way picks nothing.
    func forgetPick(_ model: CatalogModel) {
        guard UserDefaults.standard.string(forKey: Self.pickKey) == model.id else { return }
        UserDefaults.standard.removeObject(forKey: Self.pickKey)
    }

    // MARK: - Trying it

    /// Whether there's no connection of any kind.
    var isOffline: Bool {
        downloads.offline || isDebugOffline
    }

    /// `-offline`: as if there were none, where it can't be turned off (the simulator).
    private var isDebugOffline: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-offline")
        #else
        false
        #endif
    }

    /// Follows the answer to a question asked with no connection. It counts when all of it came
    /// that way, from the model on this device, to its own end.
    func watch(_ chat: Conversation, engine: Engine) {
        guard isOffline else { return }
        let connections = downloads.connections
        Task {
            while engine.running == chat.persistentModelID { try? await Task.sleep(for: .milliseconds(300)) }
            guard isOffline, isDebugOffline || downloads.connections == connections, chat.modelContext != nil, !chat.isDeleted, let reply = chat.messages.last, !reply.isUser,
                  reply.finished, reply.error == nil, !reply.content.isEmpty, reply.cutOff == nil,
                  let made = reply.metrics, made.stopped != true, made.modeRaw != Mode.mac.rawValue,
                  let model = CatalogModel.all.first(where: { $0.name == made.modelTitle }) else { return }
            lastTest = Test(date: .now, model: model.id)
        }
    }

    // MARK: - What to read

    /// Articles worth reading before they're needed, for these answers, from the guides that are
    /// here. (`-ui shelves` checks them all.)
    func reading(_ answers: Answers) -> [ArticleRequest] {
        Self.topics(answers).filter { library.files[$0.pack] != nil }.map(\.article)
    }

    /// Every article any answers lead to, whether or not its guide is here.
    static var allReading: [ArticleRequest] { topics(Answers(home: Set(Home.allCases), hazards: Set(Hazard.allCases))).map(\.article) }

    private static func topics(_ answers: Answers) -> [Topic] {
        var seen = Set<String>()
        let all = Hazard.allCases.filter(answers.hazards.contains).flatMap { hazardReading[$0] ?? [] }
            + Home.allCases.filter(answers.home.contains).flatMap { homeReading[$0] ?? [] } + always
        return all.filter { seen.insert($0.id).inserted }
    }

    private struct Topic {
        let title: String, pack: String, path: String, source: String
        var id: String { "\(pack)/\(path)" }
        var article: ArticleRequest { ArticleRequest(id: id, title: title, source: source) }
        static func health(_ title: String, _ path: String? = nil) -> Topic {
            Topic(title: title, pack: "wikipedia_en_medicine", path: path ?? title.replacingOccurrences(of: " ", with: "_"), source: "WikiMed")
        }
        static func travel(_ title: String, _ path: String) -> Topic {
            Topic(title: title, pack: "wikivoyage_en_all", path: path, source: "Wikivoyage")
        }
    }

    private static let water = Topic.health("Making water safe", "Portable_water_purification")
    private static let boil = Topic.health("Boil-water notices", "Boil-water_advisory")
    private static let hazardReading: [Hazard: [Topic]] = [
        .power: [.health("Carbon monoxide", "Carbon_monoxide_poisoning"), boil],
        .tornado: [.travel("Tornadoes", "Tornado_safety"), .health("Crush injuries", "Crush_injury")],
        .hurricane: [.travel("Hurricanes", "Cyclones"), water],
        .flood: [.travel("Flash floods", "Flash_floods"), boil, water],
        .winter: [.travel("Cold weather", "Cold_weather"), .travel("Winter driving", "Winter_driving"), .health("Hypothermia"),
                  .health("Carbon monoxide", "Carbon_monoxide_poisoning")],
        .heat: [.travel("Hot weather", "Hot_weather"), .health("Heat illness")],
        .earthquake: [.travel("Earthquakes", "Earthquake_safety"), .health("Crush injuries", "Crush_injury"), water],
        .wildfire: [.travel("Wildfires", "Wildfires"), .health("Smoke inhalation")],
    ]
    private static let homeReading: [Home: [Topic]] = [
        .children: [.health("Choking"), .health("Fever")],
        .baby: [.health("Baby formula", "Infant_formula"), .health("Rehydration", "Oral_rehydration_therapy")],
        .older: [.health("Falls", "Falls_in_older_adults"), .health("Heat illness")],
        .pets: [.travel("Traveling with pets", "Travelling_with_pets")],
        .medicine: [.travel("Traveling with medicine", "Medication")],
    ]
    private static let always: [Topic] = [
        .health("CPR", "Cardiopulmonary_resuscitation"), .health("Severe bleeding", "Emergency_bleeding_control"), .health("First aid kit"),
    ]
}
#endif

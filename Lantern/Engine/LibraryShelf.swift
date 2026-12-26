// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import LlamaKit

/// One of the library's archives as something to look things up in: First Aid rather than WikiMed,
/// with a few articles to start from. An archive Lantern doesn't know is a shelf by its own title.
struct LibraryShelf: Hashable, Identifiable {
    /// An article to start from, by its path in the archive (`-ui shelves` checks them all).
    struct Topic: Hashable {
        let title: String
        let path: String
        init(_ title: String, _ path: String? = nil) {
            self.title = title
            self.path = path ?? title.replacingOccurrences(of: " ", with: "_")
        }
    }

    /// The archive's id.
    let id: String
    let title: String
    /// The archive, in a word or two.
    let source: String
    let symbol: String
    /// What it's for, where there's room.
    var hint = ""
    var topics: [Topic] = []

    func article(_ topic: Topic) -> ArticleRequest {
        ArticleRequest(id: "\(id)/\(topic.path)", title: topic.title, source: source)
    }

    /// The most the new chat's page shows.
    static let most = 4

    /// The shelves a model answering now would look on: this device's own packs, else those of the
    /// Mac that answers. The ones Lantern knows come first.
    static func all(_ engine: Engine) -> [LibraryShelf] {
        var library = LibraryInfo.answering(engine)
        #if !targetEnvironment(macCatalyst)
        library = LibraryInfo.device ?? library
        #endif
        guard let library, library.state == .ready else { return [] }
        return shelves(library.sources.filter(\.searched).map { ($0.id, $0.title) })
    }

    static func shelves(_ sources: [(id: String, title: String)]) -> [LibraryShelf] {
        var rest = sources
        var known: [LibraryShelf] = []
        for kind in kinds {
            guard let i = kind.ids.lazy.compactMap({ id in rest.firstIndex { $0.id == id } }).first else { continue }
            let id = rest.remove(at: i).id
            known.append(LibraryShelf(id: id, title: kind.title, source: kind.sources[id] ?? kind.source, symbol: kind.symbol,
                                      hint: kind.hint, topics: kind.topics))
        }
        return known + rest.map { LibraryShelf(id: $0.id, title: $0.title, source: "In your library", symbol: "book.closed") }
    }

    /// `ids`: the archives it can be, the first one here being it.
    private struct Kind {
        let ids: [String]
        let title: String
        let source: String
        var sources: [String: String] = [:]
        let symbol: String
        let hint: String
        let topics: [Topic]
    }

    private static let nhs = "www.nhs.uk/medicines/"
    private static let kinds: [Kind] = [
        Kind(ids: ["wikipedia_en_medicine", "mdwiki_en_all"], title: "First Aid", source: "WikiMed", sources: ["mdwiki_en_all": "MDWiki"],
             symbol: "cross.case", hint: "A burn, a fever, a sprained ankle",
             topics: [.init("Burns", "Burn"), .init("Choking"), .init("CPR", "Cardiopulmonary_resuscitation"),
                      .init("Severe bleeding", "Emergency_bleeding_control"), .init("Sprains", "Sprain"), .init("Broken bones", "Bone_fracture"),
                      .init("Fever"), .init("Dehydration"), .init("Heat stroke"), .init("Hypothermia"),
                      .init("Allergic reactions", "Anaphylaxis"), .init("Concussion"), .init("Food poisoning", "Foodborne_illness"),
                      .init("Carbon monoxide", "Carbon_monoxide_poisoning")]),
        Kind(ids: ["nhs.uk_en_medicines"], title: "Medicines", source: "NHS A to Z", symbol: "pills",
             hint: "What it does and how to take it",
             topics: [.init("Ibuprofen", nhs + "ibuprofen-for-adults/"), .init("Acetaminophen (paracetamol)", nhs + "paracetamol-for-adults/"),
                      .init("Aspirin", nhs + "aspirin/"), .init("Diphenhydramine (Benadryl)", nhs + "diphenhydramine/how-and-when-to-take-or-use-diphenhydramine/"),
                      .init("Cetirizine", nhs + "cetirizine/how-and-when-to-take-cetirizine/"), .init("Amoxicillin", nhs + "amoxicillin/how-and-when-to-take-amoxicillin/"),
                      .init("Albuterol (salbutamol) inhaler", nhs + "salbutamol-inhaler/how-and-when-to-use-salbutamol-inhalers/"), .init("Loperamide", nhs + "loperamide/how-and-when-to-take-loperamide/"),
                      .init("Omeprazole", nhs + "omeprazole/"), .init("Lisinopril", nhs + "lisinopril/")]),
        Kind(ids: ["wikivoyage_en_all"], title: "Storms & Travel", source: "Wikivoyage", symbol: "cloud.bolt",
             hint: "A tornado, a wildfire, a long drive",
             topics: [.init("Tornadoes", "Tornado_safety"), .init("Thunderstorms"), .init("Hurricanes", "Cyclones"), .init("Wildfires"),
                      .init("Earthquakes", "Earthquake_safety"), .init("Cold weather"), .init("Hot weather"), .init("Winter driving"),
                      .init("Safe water", "Water"), .init("First aid kit", "Travel_health_kit"), .init("Camping"),
                      .init("National parks", "United_States_national_parks")]),
        Kind(ids: ["wikipedia_en_all", "wikipedia_en-simple_all"], title: "Everything", source: "Wikipedia", sources: ["wikipedia_en-simple_all": "Simple Wikipedia"], symbol: "globe",
             hint: "How a heat pump works",
             topics: [.init("Weather"), .init("Electricity"), .init("Solar power"), .init("Water purification"), .init("Food preservation"),
                      .init("Radio"), .init("Moon"), .init("Photosynthesis"), .init("Earthquake"), .init("United States")]),
    ]

    /// Whether a shelf can be searched by itself: this device's can, a Mac's library only whole.
    static func searchesShelves(_ engine: Engine) -> Bool {
        #if targetEnvironment(macCatalyst)
        false
        #else
        engine.library.isReady
        #endif
    }

    /// Articles for words someone typed: on this device's shelf, or in the whole library.
    static func search(_ query: String, on shelf: LibraryShelf?, engine: Engine) async -> LibraryLookup {
        var lookup = LibraryLookup.search(query)
        #if !targetEnvironment(macCatalyst)
        if engine.library.isReady {
            lookup.results = await engine.library.local.search(query, source: shelf?.id, limit: 20)
            return lookup
        }
        #endif
        guard let link = ModelSelection.shared.link ?? (engine.mac.isConfigured ? engine.mac : nil) else { return lookup }
        if link.route.host == nil { await link.resolve() }
        lookup = await link.lookUp(lookup)
        return lookup
    }
}

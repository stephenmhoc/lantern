// SPDX-License-Identifier: GPL-3.0-or-later

#if !targetEnvironment(macCatalyst)
import Foundation

/// Kiwix's public catalog (OPDS, https://library.kiwix.org) and its files' checksums. Nothing but
/// a pack's name is sent.
nonisolated enum KiwixCatalog {
    struct Problem: Error { let message: String }

    /// The newest edition of a pack.
    static func newest(_ pack: LibraryPack) async throws -> LibraryEdition {
        var parts = URLComponents(string: "https://opds.library.kiwix.org/catalog/v2/entries")!
        parts.queryItems = [.init(name: "name", value: pack.id), .init(name: "count", value: "50")]
        let entries = Entries(try await get(parts.url!))
        let editions = entries.found.filter { $0.name == pack.id && $0.flavour == pack.flavour }.compactMap { entry -> LibraryEdition? in
            // The link may be to the file or to its list of mirrors, beside it.
            let link = entry.link.hasSuffix(".meta4") ? String(entry.link.dropLast(6)) : entry.link
            guard let url = URL(string: link), isKiwix(url),
                  // Its name becomes a file's here: nothing that could lead out of the folder.
                  url.lastPathComponent.wholeMatch(of: /[A-Za-z0-9._-]+\.zim/) != nil, url.lastPathComponent.hasPrefix(pack.id + "_"), entry.bytes > 0 else { return nil }
            return LibraryEdition(url: url, bytes: entry.bytes)
        }
        guard let newest = editions.max(by: { $0.filename < $1.filename }) else {
            throw Problem(message: "Kiwix doesn't have \(pack.title) right now. Try again later.")
        }
        return newest
    }

    /// An edition's SHA-256, from Kiwix itself: the file comes from a mirror.
    static func checksum(of edition: LibraryEdition) async throws -> String {
        let text = String(decoding: try await get(edition.url.appendingPathExtension("sha256")), as: UTF8.self)
        guard let hash = text.split(whereSeparator: \.isWhitespace).first, hash.count == 64, hash.allSatisfy(\.isHexDigit) else {
            throw Problem(message: "Kiwix's checksum for this file couldn't be read. Try again later.")
        }
        return hash.lowercased()
    }

    private static func isKiwix(_ url: URL) -> Bool {
        url.scheme == "https" && url.host().map { $0 == "kiwix.org" || $0.hasSuffix(".kiwix.org") } == true
    }

    private static func get(_ url: URL) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url.map(isKiwix) == true else {
            throw Problem(message: "Kiwix isn't answering right now. Try again later.")
        }
        return data
    }

    /// The catalog's entries: each one's name, flavour, file and size.
    private final class Entries: NSObject, XMLParserDelegate {
        struct Entry { var name = "", flavour = "", link = "", bytes: Int64 = 0 }
        private(set) var found: [Entry] = []
        private var entry: Entry?
        private var path: [String] = []
        private var text = ""

        init(_ data: Data) {
            super.init()
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.parse()
        }

        func parser(_: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            path.append(name)
            text = ""
            if name == "entry" { entry = Entry() }
            if name == "link", attributes["type"] == "application/x-zim", let href = attributes["href"] {
                entry?.link = href
                entry?.bytes = Int64(attributes["length"] ?? "") ?? 0
            }
        }

        func parser(_: XMLParser, foundCharacters string: String) { text += string }

        func parser(_: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            path.removeLast()
            // Only the entry's own: its author and publisher have names too.
            if path.last == "entry" {
                let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if name == "name" { entry?.name = value }
                if name == "flavour" { entry?.flavour = value }
            }
            if name == "entry", let done = entry {
                found.append(done)
                entry = nil
            }
        }
    }
}
#endif

import ArgumentParser
import Foundation

struct MangaID: Hashable, Codable, CustomStringConvertible, ExpressibleByArgument {
    let sourceKey: String
    let mangaKey: String

    init(sourceKey: String, mangaKey: String) {
        self.sourceKey = sourceKey
        self.mangaKey = mangaKey
    }

    /// Splits at the first slash, as manga keys can contain more of them.
    init?(argument: String) {
        guard let slash = argument.firstIndex(of: "/") else { return nil }
        let mangaKey = argument[argument.index(after: slash)...]
        guard slash != argument.startIndex, !mangaKey.isEmpty else { return nil }
        self.init(sourceKey: String(argument[..<slash]), mangaKey: String(mangaKey))
    }

    var description: String { "\(sourceKey)/\(mangaKey)" }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let id = Self(argument: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "invalid manga id")
        }
        self = id
    }
}

/// Reduces a title to what stays the same between sources: simplified characters, no case, spacing or punctuation.
func normalizedTitle(_ title: String) -> String {
    let folded = title.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
    let simplified = folded.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? folded
    return String(simplified.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
}

/// The snapshot and queue, indexed for telling what is already in the library.
struct Catalog {
    let snapshot: Snapshot
    let pending: [Operation]

    private let mangaByID: [MangaID: Snapshot.Manga]
    private let libraryIDsByTitle: [String: [MangaID]]
    private let sourcesByKey: [String: Snapshot.Source]

    init(snapshot: Snapshot, pending: [Operation]) {
        self.snapshot = snapshot
        self.pending = pending
        mangaByID = Dictionary(snapshot.manga.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        libraryIDsByTitle = Dictionary(
            grouping: snapshot.manga.filter(\.inLibrary),
            by: { normalizedTitle($0.title) }
        ).mapValues { $0.map(\.id) }
        sourcesByKey = Dictionary(snapshot.sources.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }

    static func load(from relay: Relay) async throws -> Self {
        async let snapshot = relay.snapshot()
        async let pending = relay.operations(pendingOnly: true)
        guard let snapshot = try await snapshot else {
            throw CommandError("the app has not synced yet: pair it with aidokuctl pair, then open Aidoku on the phone")
        }
        return try await .init(snapshot: snapshot, pending: pending)
    }

    func manga(_ id: MangaID) -> Snapshot.Manga? {
        mangaByID[id]
    }

    func isInLibrary(_ id: MangaID) -> Bool {
        mangaByID[id]?.inLibrary ?? false
    }

    func pendingOperation(_ id: MangaID) -> Operation? {
        pending.last { $0.mangaID == id }
    }

    /// Entries in the library with the same title, but from somewhere else.
    func otherVersions(of title: String, excluding id: MangaID) -> [MangaID] {
        let title = normalizedTitle(title)
        return title.isEmpty ? [] : (libraryIDsByTitle[title] ?? []).filter { $0 != id }
    }

    func isAdult(_ manga: Snapshot.Manga) -> Bool {
        manga.contentRating == "nsfw" || sourcesByKey[manga.sourceKey]?.isAdult ?? false
    }

    func checkCategory(_ name: String) throws {
        guard !snapshot.categories.contains(name) else { return }
        throw CommandError("no category \(name) on the phone, available: " + snapshot.categories.joined(separator: ", "))
    }

    func source(_ key: String) throws -> Snapshot.Source {
        guard let source = sourcesByKey[key] else {
            throw CommandError("source \(key) is not installed on the phone, see: aidokuctl sources")
        }
        return source
    }

    /// The sources to use: the given ones, or all of them without the adult ones.
    func sources(_ keys: [String], includeAdult: Bool) throws -> [Snapshot.Source] {
        guard !keys.isEmpty else {
            return snapshot.sources.filter { includeAdult || !$0.isAdult }
        }
        return try keys.map { key in
            let source = try source(key)
            guard includeAdult || !source.isAdult else { throw CommandError("\(key) is an adult source, add --nsfw to use it") }
            return source
        }
    }
}

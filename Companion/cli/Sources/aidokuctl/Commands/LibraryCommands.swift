import ArgumentParser
import Foundation

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Show when the phone last synced and what is queued.")

    @OptionGroup var output: OutputOptions

    private struct Result: Encodable {
        let server: String
        let lastChangeSynced: String?
        let library: Int?
        let sources: Int?
        let queued: Int
        let pausedSites: [PausedSite]?
    }

    private struct PausedSite: Encodable {
        let site: String
        let until: String
        let reason: String?
    }

    func run() async throws {
        let relay = Relay(config: try .load())
        let snapshot = try await relay.snapshot()
        let pending = try await relay.operations(pendingOnly: true)
        try printJSON(
            Result(
                server: relay.config.url.absoluteString,
                lastChangeSynced: snapshot.map { Date(timeIntervalSince1970: $0.createdAt).ISO8601Format() },
                library: snapshot?.manga.filter(\.inLibrary).count,
                sources: snapshot?.sources.count,
                queued: pending.count,
                pausedSites: SiteGate.standard.pausedSites().map { state in
                    .init(
                        site: state.site,
                        until: Date(timeIntervalSince1970: state.pausedUntil ?? 0).ISO8601Format(),
                        reason: state.reason
                    )
                }.nonEmpty
            ),
            pretty: output.pretty
        )
    }
}

private struct LibraryItem: Encodable {
    let id: MangaID
    let title: String
    let authors: [String]?
    let tags: [String]?
    let status: String?
    let categories: [String]?
    let added: String?
    let lastRead: String?
    let chapters: Int
    let chaptersRead: Int
    let inLibrary: Bool

    init(_ manga: Snapshot.Manga) {
        id = manga.id
        title = manga.title
        authors = manga.authors.nonEmpty
        tags = manga.tags.nonEmpty
        status = manga.status == "unknown" ? nil : manga.status
        categories = manga.categories.nonEmpty
        added = formatDate(manga.dateAdded)
        lastRead = formatDate(manga.lastRead)
        chapters = manga.chapterCount
        chaptersRead = manga.chaptersRead
        inLibrary = manga.inLibrary
    }
}

private struct LibraryResult: Encodable {
    let total: Int
    let hiddenAdult: Int
    let categories: [String]?
    let manga: [LibraryItem]

    /// Most recently read first.
    init(_ manga: [Snapshot.Manga], catalog: Catalog, includeAdult: Bool, limit: Int?, categories: [String]? = nil) {
        let visible = manga.filter { includeAdult || !catalog.isAdult($0) }
            .sorted { ($0.lastRead ?? 0, $0.dateAdded ?? 0) > ($1.lastRead ?? 0, $1.dateAdded ?? 0) }
        total = visible.count
        hiddenAdult = manga.count - visible.count
        self.categories = categories
        self.manga = visible.prefix(limit ?? .max).map(LibraryItem.init)
    }
}

struct LibraryCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "library", abstract: "List the library, most recently read first.")

    @Option(help: "Only this category.") var category: String?
    @Option(help: "Only this source.") var source: String?
    @Option(help: "Show at most this many.") var limit: Int?
    @OptionGroup var content: ContentOptions
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let catalog = try await Catalog.load(from: .init(config: .load()))
        try category.map(catalog.checkCategory)
        let manga = catalog.snapshot.manga.filter {
            $0.inLibrary && (category.map($0.categories.contains) ?? true) && (source.map($0.sourceKey.elementsEqual) ?? true)
        }
        try printJSON(
            LibraryResult(manga, catalog: catalog, includeAdult: content.nsfw, limit: limit, categories: catalog.snapshot.categories),
            pretty: output.pretty
        )
    }
}

struct CategoriesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "categories", abstract: "List the phone's categories, in its order.")

    @OptionGroup var output: OutputOptions

    private struct Item: Encodable {
        let name: String
        let manga: Int
    }

    func run() async throws {
        let snapshot = try await Catalog.load(from: .init(config: .load())).snapshot
        let items = snapshot.categories.map { name in
            Item(name: name, manga: snapshot.manga.filter { $0.inLibrary && $0.categories.contains(name) }.count)
        }
        try printJSON(items, pretty: output.pretty)
    }
}

struct HistoryCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "history",
        abstract: "List what has been read, in the library or not, most recent first."
    )

    @Option(help: "Show at most this many.") var limit = 50
    @OptionGroup var content: ContentOptions
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let catalog = try await Catalog.load(from: .init(config: .load()))
        let manga = catalog.snapshot.manga.filter { $0.lastRead != nil }
        try printJSON(LibraryResult(manga, catalog: catalog, includeAdult: content.nsfw, limit: limit), pretty: output.pretty)
    }
}

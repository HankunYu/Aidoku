import AidokuRunner
import ArgumentParser
import Foundation

struct SourcesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sources", abstract: "List the sources installed on the phone.")

    @Flag(help: "Install them on this Mac, or update them, right away.") var update = false
    @OptionGroup var content: ContentOptions
    @OptionGroup var output: OutputOptions

    private struct Item: Encodable {
        let key: String
        let name: String
        let languages: [String]
        let phoneVersion: Int
        let localVersion: Int?
        let error: String?
    }

    func run() async throws {
        let catalog = try await Catalog.load(from: .init(config: .load()))
        let store = SourceStore(lists: catalog.snapshot.sourceLists)
        if update {
            try await store.refreshLists()
        }
        var items: [Item] = []
        for source in try catalog.sources([], includeAdult: content.nsfw) {
            var failure: String?
            if update {
                do {
                    try await store.install(source.key)
                } catch {
                    failure = error.localizedDescription
                }
            }
            items.append(.init(
                key: source.key,
                name: source.name,
                languages: source.languages,
                phoneVersion: source.version,
                localVersion: await store.installedVersion(source.key),
                error: failure
            ))
        }
        try printJSON(items, pretty: output.pretty)
    }
}

struct SearchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Search the sources for one or more titles.",
        discussion: """
            Quote titles with spaces. Requests to a site are spaced out, so many titles take a while;
            once a site stops answering, the rest is skipped and reported in "errors".
            """
    )

    @Argument(help: "What to search for.") var queries: [String]
    @Option(help: "Only search this source. Can be repeated.") var source: [String] = []
    @Option(help: "Results per source and title.") var limit = 6
    @OptionGroup var content: ContentOptions
    @OptionGroup var network: NetworkOptions
    @OptionGroup var output: OutputOptions

    private struct Result: Encodable {
        let query: String
        var results: [ResultItem] = []
        var errors: [String]?
    }

    func run() async throws {
        let catalog = try await Catalog.load(from: .init(config: .load()))
        let sources = try catalog.sources(source, includeAdult: content.nsfw)
        guard !sources.isEmpty else { throw CommandError("there are no sources to search") }
        let store = SourceStore(lists: catalog.snapshot.sourceLists, refresh: network.refresh)

        // sources run side by side, but each one gets its queries one at a time
        typealias Outcome = [Swift.Result<[Manga], CommandError>]
        let outcomes = await withTaskGroup(of: (Int, Outcome).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask { [queries, limit] in
                    let loaded: LoadedSource
                    do {
                        loaded = try await store.load(source.key)
                    } catch {
                        return (index, queries.map { _ in .failure(.init(error.localizedDescription)) })
                    }
                    var outcome: Outcome = []
                    for query in queries {
                        do {
                            let page = try await loaded.run { try await $0.getSearchMangaList(query: query, page: 1, filters: []) }
                            outcome.append(.success(Array(page.entries.prefix(limit))))
                        } catch {
                            outcome.append(.failure(.init(error.localizedDescription)))
                        }
                    }
                    return (index, outcome)
                }
            }
            return await group.reduce(into: [Int: Outcome]()) { $0[$1.0] = $1.1 }
        }

        let results = queries.enumerated().map { queryIndex, query in
            var result = Result(query: query)
            for sourceIndex in sources.indices {
                switch outcomes[sourceIndex]?[queryIndex] {
                    case .success(let manga):
                        result.results += manga
                            .filter { content.nsfw || $0.contentRating != .nsfw }
                            .map { ResultItem($0, catalog: catalog) }
                    case .failure(let error): result.errors = (result.errors ?? []) + [error.message]
                    case nil: break
                }
            }
            return result
        }
        try printJSON(results, pretty: output.pretty)
    }
}

struct ResumeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "resume",
        abstract: "Use a paused site again before its time is up.",
        discussion: "Only makes sense if the cause is gone, like after switching to another network. Paused sites are shown by status."
    )

    @Argument(help: "The site, as shown by status.") var site: String

    func run() throws {
        guard SiteGate.standard.pausedSites().contains(where: { $0.site == site }) else {
            throw CommandError("\(site) is not paused")
        }
        try SiteGate.standard.resume(site)
        print("Resumed \(site)")
    }
}

/// Loads the one source a command works on.
private func loadSource(_ key: String, content: ContentOptions, network: NetworkOptions) async throws -> (LoadedSource, Catalog) {
    let catalog = try await Catalog.load(from: .init(config: .load()))
    _ = try catalog.sources([key], includeAdult: content.nsfw)
    return (try await SourceStore(lists: catalog.snapshot.sourceLists, refresh: network.refresh).load(key), catalog)
}

struct ListsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "lists", abstract: "Show the rankings and lists of a source, for browse.")

    @Argument(help: "The source's key.") var source: String
    @OptionGroup var content: ContentOptions
    @OptionGroup var network: NetworkOptions
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let (loaded, _) = try await loadSource(source, content: content, network: network)
        try printJSON(try await loaded.run { try await BrowseList.all(of: $0) }, pretty: output.pretty)
    }
}

struct FiltersCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "filters", abstract: "Show the filters of a source, for browse --filter.")

    @Argument(help: "The source's key.") var source: String
    @OptionGroup var content: ContentOptions
    @OptionGroup var network: NetworkOptions
    @OptionGroup var output: OutputOptions

    private struct Item: Encodable {
        let id: String
        let title: String?
        let type: String
        var options: [String]?

        init?(_ filter: Filter) {
            id = filter.id
            title = filter.title
            switch filter.value {
                case .text: type = "text"
                case .check: type = "check"
                case .select(let select): (type, options) = ("select", select.options)
                case .multiselect(let select): (type, options) = (select.canExclude ? "multiselect, -option excludes" : "multiselect", select.options)
                case .sort, .range, .note: return nil // sort orders are part of lists
            }
        }
    }

    func run() async throws {
        let (loaded, _) = try await loadSource(source, content: content, network: network)
        try printJSON(try await loaded.run { try await $0.getSearchFilters() }.compactMap(Item.init), pretty: output.pretty)
    }
}

struct BrowseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "browse",
        abstract: "Browse a source by ranking, list or filters.",
        discussion: "Filters can be combined with a sort: list, but not with the source's own listings."
    )

    @Argument(help: "The source's key.") var source: String
    @Argument(help: "Id or name of a list, see: aidokuctl lists.") var list: String?
    @Option(help: "Filter as <filter>=<value>, see: aidokuctl filters. Can be repeated.") var filter: [String] = []
    @Option(help: "Page to load.") var page = 1
    @Option(help: "Show at most this many.") var limit = 30
    @OptionGroup var content: ContentOptions
    @OptionGroup var network: NetworkOptions
    @OptionGroup var output: OutputOptions

    private struct Result: Encodable {
        let list: String?
        let page: Int
        let hasNextPage: Bool
        let results: [ResultItem]
    }

    func run() async throws {
        let (loaded, catalog) = try await loadSource(source, content: content, network: network)
        let selected: BrowseList? = if let list {
            try BrowseList.find(list, in: try await loaded.run { try await BrowseList.all(of: $0) })
        } else {
            nil
        }
        var filters: [FilterValue] = filter.isEmpty
            ? []
            : try parseFilters(filter, available: try await loaded.run { try await $0.getSearchFilters() })

        let result: MangaPageResult
        if case .listing(let listing) = selected?.target {
            guard filters.isEmpty else { throw CommandError("filters only work with a sort: list, or without a list") }
            result = try await loaded.run { [page] in try await $0.getMangaList(listing: listing, page: page) }
        } else {
            if case .sort(let sort) = selected?.target {
                filters.append(.sort(sort))
            }
            result = try await loaded.run { [page, filters] in try await $0.getSearchMangaList(query: nil, page: page, filters: filters) }
        }
        try printJSON(
            Result(
                list: selected?.name,
                page: page,
                hasNextPage: result.hasNextPage,
                results: result.entries
                    .filter { content.nsfw || $0.contentRating != .nsfw }
                    .prefix(limit)
                    .map { ResultItem($0, catalog: catalog) }
            ),
            pretty: output.pretty
        )
    }
}

struct InfoCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "info", abstract: "Show the details of one or more manga.")

    @Argument(help: "Manga as <source>/<key>.") var ids: [MangaID]
    @OptionGroup var content: ContentOptions
    @OptionGroup var network: NetworkOptions
    @OptionGroup var output: OutputOptions

    private struct Result: Encodable {
        let manga: ResultItem?
        var description: String?
        var chapters: Int?
        var latestChapter: String?
        var error: String?
    }

    func run() async throws {
        let catalog = try await Catalog.load(from: .init(config: .load()))
        let store = SourceStore(lists: catalog.snapshot.sourceLists, refresh: network.refresh)
        var loadedSources: [String: LoadedSource] = [:]
        var results: [Result] = []
        for id in ids {
            do {
                _ = try catalog.sources([id.sourceKey], includeAdult: content.nsfw)
                let loaded: LoadedSource
                if let existing = loadedSources[id.sourceKey] {
                    loaded = existing
                } else {
                    loaded = try await store.load(id.sourceKey)
                    loadedSources[id.sourceKey] = loaded
                }
                let manga = try await loaded.details(of: id, needsChapters: true)
                results.append(.init(
                    manga: .init(manga, catalog: catalog),
                    description: manga.description?.nonEmpty,
                    chapters: manga.chapters?.count,
                    latestChapter: formatDate(manga.chapters?.compactMap(\.dateUploaded).max()?.timeIntervalSince1970)
                ))
            } catch {
                results.append(.init(manga: nil, error: "\(id): \(error.localizedDescription)"))
            }
        }
        try printJSON(results, pretty: output.pretty)
        if results.allSatisfy({ $0.error != nil }) {
            throw ExitCode.failure
        }
    }
}

extension LoadedSource {
    func details(of id: MangaID, needsChapters: Bool) async throws -> Manga {
        let manga = try await run {
            try await $0.getMangaUpdate(
                manga: .init(sourceKey: id.sourceKey, key: id.mangaKey, title: ""),
                needsDetails: true,
                needsChapters: needsChapters
            )
        }
        guard !manga.title.isEmpty else { throw CommandError("\(id) was not found") }
        return manga
    }
}

import AidokuRunner
import Foundation

/// Something a source can be browsed by: one of its listings, or one of its sort orders.
struct BrowseList: Encodable {
    enum Target {
        case listing(Listing)
        case sort(SortFilterValue)
    }

    let id: String
    let name: String
    let target: Target

    private enum CodingKeys: String, CodingKey {
        case id
        case name
    }

    static func all(of source: Source) async throws -> [Self] {
        let listings = try await source.getListings().map { Self(id: $0.id, name: $0.name, target: .listing($0)) }
        return listings + sorts(in: try await source.getSearchFilters())
    }

    static func sorts(in filters: [Filter]) -> [Self] {
        filters.flatMap { filter -> [Self] in
            guard case .sort(_, let options, _) = filter.value else { return [] }
            return options.enumerated().map { index, name in
                .init(id: "sort:\(index)", name: name, target: .sort(.init(id: filter.id, index: index, ascending: false)))
            }
        }
    }

    static func find(_ query: String, in lists: [Self]) throws -> Self {
        guard let list = lists.first(where: { $0.id == query }) ?? lists.first(where: { $0.name == query }) else {
            throw CommandError("no list \(query), available: " + lists.map { "\($0.id) (\($0.name))" }.joined(separator: ", "))
        }
        return list
    }
}

/// Turns <filter>=<value> arguments into filter values. Values can be the option's name or its id.
func parseFilters(_ arguments: [String], available: [Filter]) throws -> [FilterValue] {
    var included: [String: [String]] = [:]
    var excluded: [String: [String]] = [:]
    var values: [FilterValue] = []

    for argument in arguments {
        let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw CommandError("filters are written as <filter>=<value>: \(argument)") }
        guard let filter = available.first(where: { $0.id == parts[0] }) ?? available.first(where: { $0.title == parts[0] }) else {
            throw CommandError("no filter \(parts[0]), see: aidokuctl filters <source>")
        }

        func option(_ value: String, options: [String], ids: [String]?) throws -> String {
            if let ids, ids.contains(value) { return value }
            guard let index = options.firstIndex(of: value) else {
                throw CommandError("filter \(filter.id) has no option \(value), available: " + options.joined(separator: ", "))
            }
            return ids.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? value
        }

        switch filter.value {
            case .text:
                values.append(.text(id: filter.id, value: parts[1]))
            case .select(let select):
                values.append(.select(id: filter.id, value: try option(parts[1], options: select.options, ids: select.ids)))
            case .multiselect(let select):
                if parts[1].hasPrefix("-"), select.canExclude {
                    excluded[filter.id, default: []].append(try option(String(parts[1].dropFirst()), options: select.options, ids: select.ids))
                } else {
                    included[filter.id, default: []].append(try option(parts[1], options: select.options, ids: select.ids))
                }
            case .check:
                values.append(.check(id: filter.id, value: ["true", "1", "yes"].contains(parts[1].lowercased()) ? 1 : 0))
            case .sort, .range, .note:
                throw CommandError("filter \(filter.id) can't be set this way" + (BrowseList.sorts(in: [filter]).isEmpty ? "" : ", use a sort: list instead"))
        }
    }
    for id in Set(included.keys).union(excluded.keys).sorted() {
        values.append(.multiselect(id: id, included: included[id] ?? [], excluded: excluded[id] ?? []))
    }
    return values
}

/// A search or browse result, with how it relates to the library.
struct ResultItem: Encodable {
    let id: MangaID
    let title: String
    let authors: [String]?
    let tags: [String]?
    let status: String?
    let url: String?
    let inLibrary: Bool
    /// The type of the change waiting for the phone, if any.
    let queued: Operation.Kind?
    /// The same title in the library from another source.
    let alsoInLibraryAs: [MangaID]?

    init(_ manga: Manga, catalog: Catalog) {
        id = .init(sourceKey: manga.sourceKey, mangaKey: manga.key)
        title = manga.title
        authors = manga.authors?.nonEmpty
        tags = manga.tags?.nonEmpty
        status = manga.status == .unknown ? nil : String(describing: manga.status)
        url = manga.url?.absoluteString
        inLibrary = catalog.isInLibrary(id)
        queued = catalog.pendingOperation(id)?.type
        alsoInLibraryAs = catalog.otherVersions(of: manga.title, excluding: id).nonEmpty
    }
}

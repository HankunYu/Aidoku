import ArgumentParser
import Foundation

private struct ChangeResult: Encodable {
    let id: MangaID
    var title: String?
    /// queued, already-queued, already-in-library, not-in-library or error
    let result: String
    var alsoInLibraryAs: [MangaID]?
    var error: String?
}

private func finish(_ results: [ChangeResult], output: OutputOptions) throws {
    try printJSON(results, pretty: output.pretty)
    if results.contains(where: { $0.error != nil }) {
        throw ExitCode.failure
    }
}

struct AddCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Queue manga to be added to the library.",
        discussion: "Where they go has to be given, with either --category or --no-category."
    )

    @Argument(help: "Manga as <source>/<key>.") var ids: [MangaID]
    @Option(help: "Category on the phone to put them in, see: aidokuctl categories. Can be repeated.") var category: [String] = []
    @Flag(help: "Leave them without a category.") var noCategory = false
    @OptionGroup var output: OutputOptions

    func validate() throws {
        guard category.isEmpty == noCategory else {
            throw ValidationError("give either --category or --no-category, see: aidokuctl categories")
        }
    }

    func run() async throws {
        let relay = Relay(config: try .load())
        let catalog = try await Catalog.load(from: relay)
        try category.forEach(catalog.checkCategory)
        let store = SourceStore(lists: catalog.snapshot.sourceLists)
        var results: [ChangeResult] = []
        for id in ids {
            if let manga = catalog.manga(id), manga.inLibrary, catalog.pendingOperation(id)?.type != .remove {
                results.append(.init(id: id, title: manga.title, result: "already-in-library"))
                continue
            }
            if let operation = catalog.pendingOperation(id), operation.type == .add {
                results.append(.init(id: id, title: operation.title, result: "already-queued"))
                continue
            }
            do {
                _ = try catalog.source(id.sourceKey)
                // makes sure it exists, as the phone will only find out much later
                let manga = try await store.load(id.sourceKey).details(of: id, needsChapters: false)
                _ = try await relay.queue(.add, id, title: manga.title, categories: category)
                let others = catalog.otherVersions(of: manga.title, excluding: id).nonEmpty
                results.append(.init(id: id, title: manga.title, result: "queued", alsoInLibraryAs: others))
            } catch {
                results.append(.init(id: id, result: "error", error: error.localizedDescription))
            }
        }
        try finish(results, output: output)
    }
}

struct RemoveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "remove", abstract: "Queue manga to be removed from the library.")

    @Argument(help: "Manga as <source>/<key>.") var ids: [MangaID]
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let relay = Relay(config: try .load())
        let catalog = try await Catalog.load(from: relay)
        var results: [ChangeResult] = []
        for id in ids {
            if let operation = catalog.pendingOperation(id), operation.type == .remove {
                results.append(.init(id: id, title: operation.title, result: "already-queued"))
                continue
            }
            guard let manga = catalog.manga(id), manga.inLibrary else {
                let hint = catalog.pendingOperation(id) == nil ? nil : "it is only queued to be added, use: aidokuctl cancel"
                results.append(.init(id: id, result: "not-in-library", error: hint ?? "not in the library"))
                continue
            }
            do {
                _ = try await relay.queue(.remove, id, title: manga.title)
                results.append(.init(id: id, title: manga.title, result: "queued"))
            } catch {
                results.append(.init(id: id, title: manga.title, result: "error", error: error.localizedDescription))
            }
        }
        try finish(results, output: output)
    }
}

private struct QueueItem: Encodable {
    let operation: String
    let type: Operation.Kind
    let id: MangaID
    let title: String
    let categories: [String]?
    let status: String
    let message: String?
    let created: String

    init(_ operation: Operation) {
        self.operation = operation.id
        type = operation.type
        id = operation.mangaID
        title = operation.title
        categories = operation.categories.nonEmpty
        status = operation.status
        message = operation.message
        created = Date(timeIntervalSince1970: operation.createdAt).ISO8601Format()
    }
}

struct QueueCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "queue", abstract: "Show the changes waiting for the phone.")

    @Flag(help: "Also show changes that are done, failed or cancelled.") var all = false
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let operations = try await Relay(config: .load()).operations(pendingOnly: !all)
        try printJSON(operations.map(QueueItem.init), pretty: output.pretty)
    }
}

struct CancelCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "cancel", abstract: "Cancel a change the phone hasn't applied yet.")

    @Argument(help: "The \"operation\" field shown by queue.") var operation: String
    @OptionGroup var output: OutputOptions

    func run() async throws {
        guard operation.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil else {
            throw ValidationError("that is not an operation id, see: aidokuctl queue")
        }
        try printJSON(QueueItem(try await Relay(config: .load()).cancel(operationID: operation)), pretty: output.pretty)
    }
}

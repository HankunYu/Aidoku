//
//  CompanionManager.swift
//  Aidoku
//

import AidokuRunner
import CoreData
import Foundation

/// Lets `aidokuctl` see the library and change it: runs the operations queued on the relay, then uploads a snapshot.
actor CompanionManager {
    static let shared = CompanionManager()

    struct Summary: Sendable {
        var completed = 0
        var failed = 0
    }

    enum CompanionError: LocalizedError {
        case notConfigured
        case sourceNotInstalled(String)
        case categoryNotFound(String)
        case notSaved

        // sent to the relay as well, so these aren't localized
        var errorDescription: String? {
            switch self {
                case .notConfigured: "Invalid server address or token"
                case .sourceNotInstalled(let key): "Source \(key) is not installed or enabled"
                case .categoryNotFound(let title): "There is no category named \(title)"
                case .notSaved: "The library could not be saved"
            }
        }
    }

    private static let activationInterval: TimeInterval = 60

    private var syncTask: Task<Summary, Error>?
    private var lastActivationSync: Date?
    private var lastUpload: (configuration: CompanionConfiguration, snapshot: CompanionSnapshot)?

    /// Syncs when the app becomes active, if enabled.
    func syncOnActivation() async {
        guard
            AppSettings.companion.enabled.get(),
            lastActivationSync.map({ Date().timeIntervalSince($0) > Self.activationInterval }) ?? true
        else { return }
        lastActivationSync = Date()
        do {
            try await sync()
        } catch {
            lastActivationSync = nil
            LogManager.logger.error("CompanionManager.sync: \(error.localizedDescription)")
        }
    }

    @discardableResult
    func sync() async throws -> Summary {
        if let syncTask {
            return try await syncTask.value
        }
        let task = Task { try await performSync() }
        syncTask = task
        defer { syncTask = nil }
        return try await task.value
    }

    private func performSync() async throws -> Summary {
        guard let configuration = CompanionConfiguration.current() else { throw CompanionError.notConfigured }
        let client = CompanionClient(configuration: configuration)

        // if a report gets lost the operation runs again next time, which is fine as both kinds are idempotent
        var summary = Summary()
        for operation in try await client.pendingOperations() {
            var failure: String?
            do {
                try await perform(operation)
                summary.completed += 1
            } catch {
                failure = error.localizedDescription
                summary.failed += 1
                LogManager.logger.error("CompanionManager: failed to \(operation.type.rawValue) \(operation.mangaId): \(error)")
            }
            try await client.report(operation, failure: failure)
        }

        let snapshot = await makeSnapshot()
        if let lastUpload, lastUpload.configuration == configuration, lastUpload.snapshot.hasSameContent(as: snapshot) {
            return summary
        }
        try await client.upload(snapshot)
        lastUpload = (configuration, snapshot)
        return summary
    }
}

// MARK: Operations
extension CompanionManager {
    private func perform(_ operation: CompanionOperation) async throws {
        switch operation.type {
            case .add: try await add(operation)
            case .remove: try await remove(operation)
        }
    }

    private func isInLibrary(_ mangaId: MangaIdentifier) async -> Bool {
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.hasLibraryManga(mangaId: mangaId, context: context)
        }
    }

    private func add(_ operation: CompanionOperation) async throws {
        let mangaId = operation.mangaId
        let missingCategory = await CoreDataManager.shared.container.performBackgroundTask { context in
            operation.categories.first { !CoreDataManager.shared.hasCategory(title: $0, context: context) }
        }
        if let missingCategory {
            throw CompanionError.categoryNotFound(missingCategory)
        }

        // already there if the last report got lost, or if it was added by hand: leave its other categories alone
        if await isInLibrary(mangaId) {
            await CoreDataManager.shared.addCategoriesToManga(mangaId: mangaId, categories: operation.categories)
        } else {
            guard let source = await SourceManager.shared.source(for: operation.sourceKey) else {
                throw CompanionError.sourceNotInstalled(operation.sourceKey)
            }
            // fetched here rather than in addToLibrary, which would add an empty entry if the source fails
            let manga = try await source.getMangaUpdate(
                manga: .init(sourceKey: operation.sourceKey, key: operation.mangaKey, title: operation.title),
                needsDetails: true,
                needsChapters: true
            )
            await MangaManager.shared.addToLibrary(manga: manga, chapters: manga.chapters ?? [])
            guard await isInLibrary(mangaId) else { throw CompanionError.notSaved }
            // the choice made in aidokuctl replaces the default category
            await CoreDataManager.shared.setMangaCategories(mangaId: mangaId, categories: operation.categories)
        }
        await MainActor.run {
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
        }
    }

    private func remove(_ operation: CompanionOperation) async throws {
        guard await isInLibrary(operation.mangaId) else { return }
        await MangaManager.shared.removeFromLibrary(mangaIds: [operation.mangaId])
        guard await !isInLibrary(operation.mangaId) else { throw CompanionError.notSaved }
    }
}

// MARK: Snapshot
extension CompanionManager {
    private struct ReadingRecord {
        var chaptersRead = 0
        var lastRead = Date.distantPast
    }

    func makeSnapshot() async -> CompanionSnapshot {
        let sources = await SourceManager.shared.getSourceInfos(includeDisabled: false).map {
            CompanionSnapshot.Source(
                key: $0.sourceId,
                name: $0.name,
                version: $0.version,
                languages: $0.languages,
                contentRating: $0.contentRating.rawValue
            )
        }
        let sourceLists = await SourceManager.shared.getSourceListURLs().map(\.absoluteString).sorted()

        return await CoreDataManager.shared.container.performBackgroundTask { context in
            let records = Self.readingRecords(context: context)
            let manga = CoreDataManager.shared.getManga(context: context)
                .compactMap { Self.item(for: $0, record: records[$0.identifier]) }
                .sorted { ($0.sourceKey, $0.mangaKey) < ($1.sourceKey, $1.mangaKey) }
            return CompanionSnapshot(
                createdAt: Date().timeIntervalSince1970,
                manga: manga,
                categories: CoreDataManager.shared.getCategoryTitles(context: context),
                sources: sources,
                sourceLists: sourceLists
            )
        }
    }

    private static func readingRecords(context: NSManagedObjectContext) -> [MangaIdentifier: ReadingRecord] {
        // only the needed columns, as there can be tens of thousands of these
        let request = NSFetchRequest<NSDictionary>(entityName: "History")
        request.resultType = .dictionaryResultType
        request.propertiesToFetch = ["sourceId", "mangaId", "completed", "dateRead"]
        let rows = (try? context.fetch(request)) ?? []
        return rows.reduce(into: [:]) { records, row in
            guard let sourceKey = row["sourceId"] as? String, let mangaKey = row["mangaId"] as? String else { return }
            let id = MangaIdentifier(sourceKey: sourceKey, mangaKey: mangaKey)
            var record = records[id] ?? .init()
            if row["completed"] as? Bool ?? false {
                record.chaptersRead += 1
            }
            if let dateRead = row["dateRead"] as? Date {
                record.lastRead = max(record.lastRead, dateRead)
            }
            records[id] = record
        }
    }

    private static func item(for object: MangaObject, record: ReadingRecord?) -> CompanionSnapshot.Manga? {
        let libraryObject = object.libraryObject
        guard libraryObject != nil || record != nil else { return nil }
        let manga = object.toNewManga()
        let categories = (libraryObject?.categories?.allObjects as? [CategoryObject] ?? [])
            .filter { !$0.group }
            .compactMap(\.title)
            .sorted()
        return .init(
            sourceKey: object.sourceId,
            mangaKey: object.id,
            title: object.title,
            authors: manga.authors ?? [],
            tags: manga.tags ?? [],
            status: String(describing: manga.status),
            contentRating: String(describing: manga.contentRating),
            url: object.url,
            inLibrary: libraryObject != nil,
            categories: categories,
            dateAdded: libraryObject?.dateAdded.timeIntervalSince1970,
            lastRead: record?.lastRead.timeIntervalSince1970,
            chapterCount: object.chapters?.count ?? 0,
            chaptersRead: record?.chaptersRead ?? 0
        )
    }
}

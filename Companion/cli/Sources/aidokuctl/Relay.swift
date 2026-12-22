import Foundation

/// The app's library, as uploaded by CompanionManager. Mirrors CompanionSnapshot in the app.
struct Snapshot: Codable {
    struct Manga: Codable {
        let sourceKey: String
        let mangaKey: String
        let title: String
        let authors: [String]
        let tags: [String]
        let status: String
        let contentRating: String
        let url: String?
        let inLibrary: Bool
        let categories: [String]
        let dateAdded: Double?
        let lastRead: Double?
        let chapterCount: Int
        let chaptersRead: Int

        var id: MangaID { .init(sourceKey: sourceKey, mangaKey: mangaKey) }
    }

    struct Source: Codable {
        let key: String
        let name: String
        let version: Int
        let languages: [String]
        let contentRating: Int

        var isAdult: Bool { contentRating >= 2 }
    }

    let createdAt: Double
    let manga: [Manga]
    let categories: [String]
    let sources: [Source]
    let sourceLists: [String]
}

struct Operation: Codable {
    enum Kind: String, Codable {
        case add
        case remove
    }

    let id: String
    let type: Kind
    let sourceKey: String
    let mangaKey: String
    let title: String
    let categories: [String]
    let status: String
    let message: String?
    let createdAt: Double

    var mangaID: MangaID { .init(sourceKey: sourceKey, mangaKey: mangaKey) }
}

struct Relay {
    let config: Config

    private struct SnapshotResponse: Decodable {
        let snapshot: Snapshot
    }
    private struct OperationsResponse: Decodable {
        let operations: [Operation]
    }
    private struct ErrorResponse: Decodable {
        let error: String
    }
    private struct NewOperation: Encodable {
        let type: Operation.Kind
        let sourceKey: String
        let mangaKey: String
        let title: String
        let categories: [String]
    }

    /// Nil if the app has never synced.
    func snapshot() async throws -> Snapshot? {
        let (status, data) = try await send("GET", "v1/snapshot", accepting: [404])
        return status == 404 ? nil : try JSONDecoder().decode(SnapshotResponse.self, from: data).snapshot
    }

    func operations(pendingOnly: Bool) async throws -> [Operation] {
        let (_, data) = try await send("GET", "v1/operations", query: pendingOnly ? "status=pending" : nil)
        return try JSONDecoder().decode(OperationsResponse.self, from: data).operations
    }

    func queue(_ type: Operation.Kind, _ id: MangaID, title: String, categories: [String] = []) async throws -> Operation {
        let body = NewOperation(type: type, sourceKey: id.sourceKey, mangaKey: id.mangaKey, title: title, categories: categories)
        let (_, data) = try await send("POST", "v1/operations", body: JSONEncoder().encode(body))
        return try JSONDecoder().decode(Operation.self, from: data)
    }

    func cancel(operationID: String) async throws -> Operation {
        let (_, data) = try await send("DELETE", "v1/operations/\(operationID)")
        return try JSONDecoder().decode(Operation.self, from: data)
    }

    private func send(
        _ method: String,
        _ path: String,
        query: String? = nil,
        body: Data? = nil,
        accepting accepted: Set<Int> = []
    ) async throws -> (Int, Data) {
        var components = URLComponents(url: config.url.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        components?.query = query
        guard let url = components?.url else { throw CommandError("invalid server URL") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) || accepted.contains(status) else {
            let message = (try? JSONDecoder().decode(ErrorResponse.self, from: data))?.error
            throw CommandError("relay: HTTP \(status)" + (message.map { ", \($0)" } ?? ""))
        }
        return (status, data)
    }
}

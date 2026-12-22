import AidokuRunner
import Foundation
import ZIPFoundation

/// Runs the phone's sources on this Mac, installing them from the phone's source lists.
actor SourceStore {
    struct ListEntry: Codable {
        let id: String
        let version: Int
        let url: URL
    }

    private struct SourceListFile: Decodable {
        struct Item: Decodable {
            let id: String
            let version: Int
            let downloadURL: String?
        }

        let sources: [Item]
    }

    private static let listLifetime: TimeInterval = 24 * 60 * 60

    private let directory: URL
    private let listURLs: [URL]
    private var entries: [String: ListEntry]?

    init(
        lists: [String],
        directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("aidokuctl", isDirectory: true)
    ) {
        self.directory = directory
        listURLs = lists.compactMap { URL(string: $0) }
    }

    func installedVersion(_ key: String) -> Int? {
        guard
            let data = try? Data(contentsOf: location(of: key).appendingPathComponent("source.json")),
            let info = try? JSONDecoder().decode(SourceInfo.self, from: data)
        else { return nil }
        return info.info.version
    }

    /// Loads a source, first installing or updating it if needed.
    func load(_ key: String) async throws -> LoadedSource {
        try await install(key)
        let blocked = BlockedHosts()
        let source = try await Source(
            url: location(of: key),
            interpreterConfig: .init(
                printHandler: { _ in },
                requestHandler: { try await blocked.data(for: $0) }
            )
        )
        return .init(source: source, blocked: blocked)
    }

    /// Reloads the source lists instead of relying on the ones from the last day.
    func refreshLists() async throws {
        entries = try await fetchLists()
    }

    func install(_ key: String) async throws {
        let installed = installedVersion(key)
        let entry: ListEntry?
        do {
            entry = try await listEntries()[key]
        } catch {
            guard installed != nil else { throw error }
            return // keep using what is there if the lists can't be reached
        }
        guard let entry else {
            guard installed == nil else { return }
            throw CommandError("source \(key) is in none of the source lists, or uses the old format that only works in the app")
        }
        guard installed.map({ $0 < entry.version }) ?? true else { return }

        let (archive, response) = try await URLSession.shared.download(from: entry.url)
        defer { try? FileManager.default.removeItem(at: archive) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CommandError("could not download \(entry.url)") }

        let temporary = directory.appendingPathComponent("tmp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.unzipItem(at: archive, to: temporary)

        let payload = temporary.appendingPathComponent("Payload", isDirectory: true)
        let source = try await Source(url: payload)
        guard source.key == key else { throw CommandError("\(entry.url) contains \(source.key) instead of \(key)") }

        let destination = try location(of: key)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: payload)
        } else {
            try FileManager.default.moveItem(at: payload, to: destination)
        }
    }

    private func location(of key: String) throws -> URL {
        // keys come from the relay and end up in a path
        guard key.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil else {
            throw CommandError("invalid source key: \(key)")
        }
        return directory.appendingPathComponent("Sources", isDirectory: true).appendingPathComponent(key, isDirectory: true)
    }
}

// MARK: Source lists
extension SourceStore {
    private struct ListCache: Codable {
        let lists: [URL]
        let date: Date
        let entries: [String: ListEntry]
    }

    private var cacheURL: URL { directory.appendingPathComponent("lists.json") }

    private func listEntries() async throws -> [String: ListEntry] {
        if let entries { return entries }
        if
            let data = try? Data(contentsOf: cacheURL),
            let cache = try? JSONDecoder().decode(ListCache.self, from: data),
            cache.lists == listURLs,
            Date().timeIntervalSince(cache.date) < Self.listLifetime
        {
            entries = cache.entries
            return cache.entries
        }
        let fetched = try await fetchLists()
        entries = fetched
        return fetched
    }

    private func fetchLists() async throws -> [String: ListEntry] {
        var newest: [String: ListEntry] = [:]
        var failures = 0
        for url in listURLs {
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                for entry in Self.parseList(data, from: url) where entry.version > newest[entry.id]?.version ?? -1 {
                    newest[entry.id] = entry
                }
            } catch {
                failures += 1
            }
        }
        guard failures < listURLs.count || listURLs.isEmpty else { throw CommandError("no source list could be loaded") }
        if failures == 0 {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(ListCache(lists: listURLs, date: Date(), entries: newest)).write(to: cacheURL, options: .atomic)
        }
        return newest
    }

    /// Lists in the old format come out empty, as their sources can't run here anyway.
    static func parseList(_ data: Data, from url: URL) -> [ListEntry] {
        guard let list = try? JSONDecoder().decode(SourceListFile.self, from: data) else { return [] }
        return list.sources.compactMap { item in
            guard let path = item.downloadURL, let download = URL(string: path, relativeTo: url)?.absoluteURL else { return nil }
            return .init(id: item.id, version: item.version, url: download)
        }
    }
}

/// Makes the requests of a source, remembering which hosts answered with a Cloudflare challenge.
actor BlockedHosts {
    private(set) var hosts: Set<String> = []

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        var request = request
        request.timeoutInterval = min(request.timeoutInterval, 30)
        let (data, response) = try await URLSession.shared.data(for: request)
        if
            let response = response as? HTTPURLResponse,
            [403, 503].contains(response.statusCode),
            response.value(forHTTPHeaderField: "Server")?.lowercased().hasPrefix("cloudflare") ?? false,
            let host = request.url?.host
        {
            hosts.insert(host)
        }
        return (data, response)
    }
}

struct LoadedSource: Sendable {
    let source: Source
    let blocked: BlockedHosts

    /// Runs something on the source, turning its errors into something readable.
    func run<T: Sendable>(_ body: @Sendable (Source) async throws -> T) async throws -> T {
        do {
            return try await body(source)
        } catch {
            let hosts = await blocked.hosts
            if !hosts.isEmpty {
                throw CommandError("\(source.key) is blocked by Cloudflare (\(hosts.sorted().joined(separator: ", ")))")
            }
            if case SourceError.message(let message) = error {
                throw CommandError("\(source.key): \(message)")
            }
            throw CommandError("\(source.key): \(error)")
        }
    }
}

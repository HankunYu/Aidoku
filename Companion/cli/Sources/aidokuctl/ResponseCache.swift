import CryptoKit
import Foundation

/// Keeps what the sites answered for a while, so that repeating a command makes no new requests.
struct ResponseCache: Sendable {
    private struct Entry: Codable {
        let date: Date
        let url: URL
        let headers: [String: String]
        let body: Data
    }

    static let lifetime: TimeInterval = 60 * 60
    private static let maxSize = 5 * 1024 * 1024

    let directory: URL

    func response(for request: URLRequest) -> (Data, URLResponse)? {
        guard
            let file = file(for: request),
            let entry = try? JSONDecoder().decode(Entry.self, from: Data(contentsOf: file)),
            (0..<Self.lifetime).contains(Date().timeIntervalSince(entry.date)),
            let response = HTTPURLResponse(url: entry.url, statusCode: 200, httpVersion: nil, headerFields: entry.headers)
        else { return nil }
        return (entry.body, response)
    }

    /// Stores successful answers to plain GET requests. Failing to do so is no problem.
    func store(_ data: Data, _ response: HTTPURLResponse, for request: URLRequest) {
        guard response.statusCode == 200, data.count <= Self.maxSize, let file = file(for: request), let url = response.url else { return }
        var headers: [String: String] = [:]
        for case let (name as String, value as String) in response.allHeaderFields where name.lowercased() != "set-cookie" {
            headers[name] = value
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Entry(date: Date(), url: url, headers: headers, body: data)).write(to: file, options: .atomic)
    }

    func removeExpired() {
        let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        for file in files ?? [] where file.pathExtension == "json" {
            let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, Date().timeIntervalSince(modified) > Self.lifetime {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func file(for request: URLRequest) -> URL? {
        guard request.httpMethod ?? "GET" == "GET", request.httpBody == nil, let url = request.url else { return nil }
        let headers = (request.allHTTPHeaderFields ?? [:]).map { "\($0.key.lowercased()): \($0.value)" }.sorted()
        let hash = SHA256.hash(data: Data(([url.absoluteString] + headers).joined(separator: "\n").utf8))
        return directory.appendingPathComponent(hash.map { String(format: "%02x", $0) }.joined() + ".json")
    }
}

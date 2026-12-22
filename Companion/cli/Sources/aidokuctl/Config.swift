import Foundation

struct Config: Codable, Equatable {
    let url: URL
    let token: String

    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/aidokuctl/config.json")

    init(url: String, token: String) throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: url), let host = url.host else { throw CommandError("invalid server URL") }
        guard url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "localhost"].contains(host)) else {
            throw CommandError("the server URL must use https")
        }
        guard !token.isEmpty else { throw CommandError("the token is empty") }
        self.url = url
        self.token = token
    }

    /// Reads AIDOKUCTL_URL and AIDOKUCTL_TOKEN if both are set, otherwise the config file.
    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        if let url = environment["AIDOKUCTL_URL"], let token = environment["AIDOKUCTL_TOKEN"] {
            return try .init(url: url, token: token)
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            throw CommandError("not configured, run: aidokuctl configure <server-url>")
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func save() throws {
        let directory = Self.fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: Self.fileURL)
        // created with its final permissions, so the token is never readable by others
        let created = FileManager.default.createFile(
            atPath: Self.fileURL.path,
            contents: try JSONEncoder().encode(self),
            attributes: [.posixPermissions: 0o600]
        )
        guard created else { throw CommandError("could not write \(Self.fileURL.path)") }
    }

    var pairingLink: String {
        var components = URLComponents()
        components.scheme = "aidoku"
        components.host = "companion"
        components.queryItems = [.init(name: "url", value: url.absoluteString), .init(name: "token", value: token)]
        return components.string ?? ""
    }
}

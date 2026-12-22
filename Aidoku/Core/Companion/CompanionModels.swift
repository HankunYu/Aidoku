//
//  CompanionModels.swift
//  Aidoku
//

import Foundation

/// State of the library, as uploaded to the relay. Dates are seconds since 1970.
struct CompanionSnapshot: Codable, Equatable, Sendable {
    static let currentSchema = 1

    struct Manga: Codable, Equatable, Sendable {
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
    }

    struct Source: Codable, Equatable, Sendable {
        let key: String
        let name: String
        let version: Int
        let languages: [String]
        let contentRating: Int
    }

    var schema = Self.currentSchema
    let createdAt: Double
    /// Everything in the library, plus anything else that has reading history.
    let manga: [Manga]
    let categories: [String]
    let sources: [Source]
    let sourceLists: [String]

    /// Whether both snapshots describe the same state, regardless of when they were taken.
    func hasSameContent(as other: Self) -> Bool {
        manga == other.manga
            && categories == other.categories
            && sources == other.sources
            && sourceLists == other.sourceLists
    }
}

struct CompanionOperation: Codable, Equatable, Sendable {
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

    var mangaId: MangaIdentifier {
        .init(sourceKey: sourceKey, mangaKey: mangaKey)
    }
}

struct CompanionConfiguration: Equatable, Sendable {
    let serverURL: URL
    let token: String

    /// Fails unless the token would be sent over https, or stay on this device.
    init?(serverURL: String, token: String) {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !token.isEmpty,
            let url = URL(string: serverURL.trimmingCharacters(in: .whitespacesAndNewlines)),
            let host = url.host,
            url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "localhost"].contains(host))
        else {
            return nil
        }
        self.serverURL = url
        self.token = token
    }

    /// Parses the pairing link shown by `aidokuctl pair`: aidoku://companion?url=...&token=...
    init?(pairingLink url: URL) {
        guard
            url.scheme == "aidoku",
            url.host == "companion",
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
            let serverURL = items.first(where: { $0.name == "url" })?.value,
            let token = items.first(where: { $0.name == "token" })?.value
        else {
            return nil
        }
        self.init(serverURL: serverURL, token: token)
    }

    static func current() -> Self? {
        .init(serverURL: AppSettings.companion.serverURL.get(), token: AppSettings.companion.token.get())
    }

    func save() {
        AppSettings.companion.serverURL.set(serverURL.absoluteString)
        AppSettings.companion.token.set(token)
        AppSettings.companion.enabled.set(true)
    }
}

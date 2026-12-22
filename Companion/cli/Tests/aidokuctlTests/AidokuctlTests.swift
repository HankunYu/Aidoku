@testable import aidokuctl
import AidokuRunner
import CoreImage
import Foundation
import Testing

private func entry(_ id: String, _ title: String, inLibrary: Bool = true, rating: String = "safe") -> Snapshot.Manga {
    let id = MangaID(argument: id)!
    return .init(
        sourceKey: id.sourceKey, mangaKey: id.mangaKey, title: title, authors: [], tags: [], status: "ongoing",
        contentRating: rating, url: nil, inLibrary: inLibrary, categories: [], dateAdded: nil, lastRead: nil,
        chapterCount: 0, chaptersRead: 0
    )
}

private func makeCatalog(_ manga: [Snapshot.Manga]) -> Catalog {
    .init(
        snapshot: .init(
            createdAt: 0,
            manga: manga,
            categories: ["在追"],
            sources: [
                .init(key: "a", name: "A", version: 1, languages: ["zh"], contentRating: 1),
                .init(key: "x", name: "X", version: 1, languages: ["zh"], contentRating: 2)
            ],
            sourceLists: []
        ),
        pending: []
    )
}

@Test func mangaIDsKeepSlashesInKeys() {
    #expect(MangaID(argument: "zh.a/comic/12") == .init(sourceKey: "zh.a", mangaKey: "comic/12"))
    #expect(MangaID(argument: "zh.a") == nil)
    #expect(MangaID(argument: "zh.a/") == nil)
    #expect(MangaID(argument: "/12") == nil)
}

@Test func titlesMatchAcrossScripts() {
    #expect(normalizedTitle("電鋸人") == normalizedTitle("电锯人"))
    #expect(normalizedTitle("SPY×FAMILY 間諜") == normalizedTitle("spy family 间谍"))
    #expect(normalizedTitle("电锯人") != normalizedTitle("电锯人·全彩版"))
}

@Test func catalogFindsOtherVersionsInLibraryOnly() {
    let catalog = makeCatalog([entry("a/1", "電鋸人"), entry("a/2", "迷宮飯", inLibrary: false)])
    let other = MangaID(sourceKey: "b", mangaKey: "9")
    #expect(catalog.otherVersions(of: "电锯人", excluding: other).map(\.description) == ["a/1"])
    #expect(catalog.otherVersions(of: "电锯人", excluding: .init(sourceKey: "a", mangaKey: "1")).isEmpty)
    #expect(catalog.otherVersions(of: "迷宫饭", excluding: other).isEmpty)
    #expect(catalog.otherVersions(of: "！！", excluding: other).isEmpty)
}

@Test func adultContentIsOptIn() throws {
    let catalog = makeCatalog([])
    #expect(try catalog.sources([], includeAdult: false).map(\.key) == ["a"])
    #expect(try catalog.sources([], includeAdult: true).map(\.key) == ["a", "x"])
    #expect(throws: CommandError.self) { try catalog.sources(["x"], includeAdult: false) }
    #expect(throws: CommandError.self) { try catalog.sources(["missing"], includeAdult: true) }
    #expect(catalog.isAdult(entry("x/1", "t")))
    #expect(catalog.isAdult(entry("a/1", "t", rating: "nsfw")))
    #expect(!catalog.isAdult(entry("a/1", "t")))
}

@Test func addNeedsAnExistingCategory() throws {
    #expect(throws: (any Error).self) { try AddCommand.parse(["a/1"]) }
    #expect(throws: (any Error).self) { try AddCommand.parse(["a/1", "--category", "在追", "--no-category"]) }
    #expect(try AddCommand.parse(["a/1", "--category", "在追"]).category == ["在追"])
    #expect(try AddCommand.parse(["a/1", "--no-category"]).category.isEmpty)
    let catalog = makeCatalog([])
    try catalog.checkCategory("在追")
    #expect(throws: CommandError.self) { try catalog.checkCategory("AI 推荐") }
}

@Test func filtersAcceptNamesAndIDs() throws {
    let data = Data("""
        [{"type":"sort","id":"order","options":["新","热"]},
         {"type":"select","id":"area","title":"地区","options":["全部","日本"],"ids":["all","japan"]},
         {"type":"multi-select","id":"genre","canExclude":true,"options":["冒险","恐怖"]}]
        """.utf8)
    let filters = try JSONDecoder().decode([Filter].self, from: data)
    #expect(BrowseList.sorts(in: filters).map(\.id) == ["sort:0", "sort:1"])
    #expect(try parseFilters(["地区=日本"], available: filters) == [.select(id: "area", value: "japan")])
    #expect(try parseFilters(["area=japan"], available: filters) == [.select(id: "area", value: "japan")])
    #expect(try parseFilters(["genre=冒险", "genre=-恐怖"], available: filters)
        == [.multiselect(id: "genre", included: ["冒险"], excluded: ["恐怖"])])
    #expect(throws: CommandError.self) { try parseFilters(["area=火星"], available: filters) }
    #expect(throws: CommandError.self) { try parseFilters(["order=新"], available: filters) }
    #expect(throws: CommandError.self) { try parseFilters(["area"], available: filters) }
}

@Test func sourceListsResolveDownloads() throws {
    let url = try #require(URL(string: "https://example.com/repo/index.min.json"))
    let list = Data(#"{"name":"L","sources":[{"id":"a","version":3,"downloadURL":"sources/a-v3.aix"},{"id":"b","version":1}]}"#.utf8)
    let entries = SourceStore.parseList(list, from: url)
    #expect(entries.map(\.url.absoluteString) == ["https://example.com/repo/sources/a-v3.aix"])
    #expect(SourceStore.parseList(Data(#"[{"id":"old","file":"old.aix"}]"#.utf8), from: url).isEmpty)
}

@Test func sourceKeysCannotLeaveTheDirectory() async {
    let store = SourceStore(lists: [], directory: FileManager.default.temporaryDirectory)
    await #expect(throws: CommandError.self) { try await store.load("../evil") }
}

@Test func configRequiresHTTPS() throws {
    #expect(throws: CommandError.self) { try Config(url: "http://example.com", token: "t") }
    #expect(throws: CommandError.self) { try Config(url: "https://example.com", token: " \n") }
    #expect(try Config(url: "http://127.0.0.1:8787", token: "t\n").token == "t")
}

@Test func pairingCodeScans() throws {
    let link = try Config(url: "https://relay.example.com", token: "abc+/=&d").pairingLink
    let items = URLComponents(string: link)?.queryItems
    #expect(items?.first { $0.name == "token" }?.value == "abc+/=&d")

    // draw the printed blocks again and let the system read them
    let rows = try qrCode(for: link).split(separator: "\n").map { $0.dropFirst("\u{1B}[30;107m".count).dropLast("\u{1B}[0m".count) }
    let scale = 8
    let (width, height) = (rows[0].count, rows.count * 2)
    let context = try #require(CGContext(
        data: nil, width: width * scale, height: height * scale, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
    ))
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width * scale, height: height * scale))
    context.setFillColor(gray: 0, alpha: 1)
    for (row, line) in rows.enumerated() {
        for (x, block) in line.enumerated() {
            for (offset, dark) in [(0, "█▀".contains(block)), (1, "█▄".contains(block))] where dark {
                let y = height - 1 - (row * 2 + offset)
                context.fill(CGRect(x: x * scale, y: y * scale, width: scale, height: scale))
            }
        }
    }
    let image = CIImage(cgImage: try #require(context.makeImage()))
    let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil)
    #expect((detector?.features(in: image).first as? CIQRCodeFeature)?.messageString == link)
}

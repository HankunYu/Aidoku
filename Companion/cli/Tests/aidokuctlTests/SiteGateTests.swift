@testable import aidokuctl
import Foundation
import Network
import Testing

/// A clock that only moves when something sleeps on it, or when told to.
private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 1_800_000_000

    var now: TimeInterval { lock.withLock { time } }
    func advance(by seconds: TimeInterval) { lock.withLock { time += seconds } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("aidokuctl-tests-\(UUID().uuidString)", isDirectory: true)
}

private func makeGate(_ clock: Clock, directory: URL = temporaryDirectory()) -> SiteGate {
    .init(directory: directory, now: { clock.now }, sleep: { clock.advance(by: $0) })
}

private func answer(_ request: URLRequest, status: Int = 200, headers: [String: String] = [:]) -> (Data, URLResponse) {
    (Data("ok".utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
}

private func request(_ url: String) -> URLRequest {
    .init(url: URL(string: url)!)
}

/// Answers every connection with the same bytes, or just closes it if there are none.
private func startServer(answer: String?, connections: Counter) async throws -> (NWListener, URL) {
    let listener = try NWListener(using: .tcp, on: .any)
    listener.newConnectionHandler = { connection in
        connections.increment()
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
            guard let answer else { return connection.cancel() }
            connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
    let port = await withCheckedContinuation { continuation in
        listener.stateUpdateHandler = { state in
            if case .ready = state { continuation.resume(returning: listener.port!.rawValue) }
        }
        listener.start(queue: .global())
    }
    return (listener, URL(string: "http://127.0.0.1:\(port)/")!)
}

@Test func sitesAreSharedBySubdomains() throws {
    func site(_ url: String) -> String? { URL(string: url).flatMap(SiteGate.site) }
    #expect(site("https://www.manhuagui.com/a") == "manhuagui.com")
    #expect(site("https://TW.manhuagui.com") == "manhuagui.com")
    #expect(site("https://manhuagui.com") == "manhuagui.com")
    #expect(site("https://api.example.co.uk") == "example.co.uk")
    #expect(site("http://127.0.0.1:80/") == "127.0.0.1")
    #expect(site("file:///tmp") == nil)
}

@Test func requestsAreSpacedOutPerSite() async throws {
    let clock = Clock()
    let gate = makeGate(clock)
    let start = clock.now
    try await gate.enter("a.com", limits: .init())
    #expect(clock.now == start)
    try await gate.enter("b.com", limits: .init())
    #expect(clock.now == start)
    try await gate.enter("a.com", limits: .init())
    #expect((4...6).contains(clock.now - start))
}

@Test func parallelCommandsGetDifferentSlots() async throws {
    let directory = temporaryDirectory()
    let now = Clock().now
    let delays = try await withThrowingTaskGroup(of: TimeInterval.self) { group in
        for _ in 0..<12 {
            group.addTask {
                let slept = Clock()
                let gate = SiteGate(directory: directory, now: { now }, sleep: { slept.advance(by: $0) })
                try await gate.enter("a.com", limits: .init())
                return slept.now - now
            }
        }
        return try await group.reduce(into: []) { $0.append($1) }.sorted()
    }
    #expect(delays.first == 0)
    #expect(zip(delays, delays.dropFirst()).allSatisfy { $1 - $0 >= 3.999 })
}

@Test func requestsInTheWindowAreLimited() async throws {
    let clock = Clock()
    let gate = makeGate(clock)
    let limits = SiteLimits(interval: 1, maxRequests: 3)
    for _ in 0..<3 { try await gate.enter("a.com", limits: limits) }
    await #expect(throws: CommandError.self) { try await gate.enter("a.com", limits: limits) }
    clock.advance(by: SiteLimits.window)
    try await gate.enter("a.com", limits: limits)
}

@Test func pausesGrowUntilSomethingWorks() async throws {
    let clock = Clock()
    let gate = makeGate(clock)
    for pause in [300.0, 1800, 7200, 7200] {
        _ = try gate.failed("a.com", reason: "timed out")
        _ = try gate.failed("a.com", reason: "timed out") // failing together counts once
        try gate.succeeded("a.com") // and a late answer doesn't end the pause
        clock.advance(by: pause - 1)
        await #expect(throws: CommandError.self) { try await gate.enter("a.com", limits: .init()) }
        #expect(gate.pausedSites().map(\.site) == ["a.com"])
        clock.advance(by: 2)
        #expect(gate.pausedSites().isEmpty)
        try await gate.enter("a.com", limits: .init())
    }
    try gate.succeeded("a.com")
    _ = try gate.failed("a.com", reason: "timed out")
    clock.advance(by: 301)
    try await gate.enter("a.com", limits: .init())

    _ = try gate.failed("a.com", reason: "timed out")
    try gate.resume("a.com")
    try await gate.enter("a.com", limits: .init())
}

@Test func waitingRequestsStopWhenTheSiteFails() async throws {
    let clock = Clock()
    let directory = temporaryDirectory()
    let other = makeGate(clock, directory: directory)
    let gate = SiteGate(directory: directory, now: { clock.now }, sleep: { _ in _ = try other.failed("a.com", reason: "timed out") })
    try await gate.enter("a.com", limits: .init())
    await #expect(throws: CommandError.self) { try await gate.enter("a.com", limits: .init()) }
}

@Test func answersAreReused() async throws {
    let cache = ResponseCache(directory: temporaryDirectory())
    let calls = Counter()
    func network(refresh: Bool = false) -> SourceNetwork {
        .init(gate: makeGate(Clock()), limits: .init(), cache: cache, refresh: refresh) { request in
            calls.increment()
            return answer(request, status: request.url!.path == "/missing" ? 404 : 200, headers: ["X-Test": "1", "Set-Cookie": "a=b"])
        }
    }
    _ = try await network().data(for: request("https://a.com/1"))
    let (data, response) = try await network().data(for: request("https://a.com/1"))
    #expect(calls.value == 1)
    #expect(String(decoding: data, as: UTF8.self) == "ok")
    #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Test") == "1")
    #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Set-Cookie") == nil)

    _ = try await network(refresh: true).data(for: request("https://a.com/1"))
    #expect(calls.value == 2)
    var post = request("https://a.com/1")
    post.httpMethod = "POST"
    for _ in 0..<2 { _ = try await network().data(for: post) }
    #expect(calls.value == 4)
    for _ in 0..<2 { _ = try await network().data(for: request("https://a.com/missing")) }
    #expect(calls.value == 6)
}

@Test func beingOfflineIsNotTheSitesFault() async throws {
    let gate = makeGate(Clock())
    for code in [URLError.Code.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed] {
        let network = SourceNetwork(gate: gate, limits: .init(), cache: .init(directory: temporaryDirectory())) { _ in throw URLError(code) }
        await #expect(throws: (any Error).self) { try await network.data(for: request("https://a.com/")) }
        #expect(await network.takeProblems().count == 1)
    }
    #expect(gate.pausedSites().isEmpty)
}

@Test(arguments: [nil, "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"])
func failingSitesGetNoMoreRequests(response: String?) async throws {
    let connections = Counter()
    let (listener, url) = try await startServer(answer: response, connections: connections)
    defer { listener.cancel() }
    let gate = makeGate(Clock())
    let network = SourceNetwork(gate: gate, limits: .init(), cache: .init(directory: temporaryDirectory()))
    _ = try? await network.data(for: .init(url: url))
    let made = connections.value // the system may retry a closed connection by itself
    #expect(made > 0)
    #expect(gate.pausedSites().map(\.site) == ["127.0.0.1"])
    for _ in 0..<5 {
        await #expect(throws: CommandError.self) { try await network.data(for: .init(url: url)) }
    }
    #expect(connections.value == made)
    #expect(await network.takeProblems().count == 1)
}

@Test func limitsComeFromTheFile() throws {
    let file = temporaryDirectory().appendingPathExtension("json")
    #expect(try SiteLimits.load(for: "a", from: file) == .init())
    try Data(#"{"a":{"interval":1},"b":{"maxRequests":5}}"#.utf8).write(to: file)
    #expect(try SiteLimits.load(for: "a", from: file) == .init(interval: 1))
    #expect(try SiteLimits.load(for: "b", from: file) == .init(maxRequests: 5))
    #expect(try SiteLimits.load(for: "c", from: file) == .init())
    try Data("{".utf8).write(to: file)
    #expect(throws: CommandError.self) { try SiteLimits.load(for: "a", from: file) }
}

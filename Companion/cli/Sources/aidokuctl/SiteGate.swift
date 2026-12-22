import Foundation

/// How fast the requests of a source may go out. The defaults are careful, as sites block whole addresses.
struct SiteLimits: Codable, Equatable {
    static let window: TimeInterval = 10 * 60
    static let fileURL = Config.fileURL.deletingLastPathComponent().appendingPathComponent("limits.json")

    /// Seconds between two requests to a site. Up to half of it is added at random.
    var interval: TimeInterval = 4
    /// Requests to a site within the window.
    var maxRequests = 20

    init(interval: TimeInterval = 4, maxRequests: Int = 20) {
        self.interval = interval
        self.maxRequests = maxRequests
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        interval = max(0, try container.decodeIfPresent(TimeInterval.self, forKey: .interval) ?? interval)
        maxRequests = max(1, try container.decodeIfPresent(Int.self, forKey: .maxRequests) ?? maxRequests)
    }

    /// Reads the limits of a source from the limits file, which maps source keys to what differs from the defaults.
    static func load(for sourceKey: String, from url: URL = fileURL) throws -> Self {
        guard let data = try? Data(contentsOf: url) else { return .init() }
        do {
            return try JSONDecoder().decode([String: Self].self, from: data)[sourceKey] ?? .init()
        } catch {
            throw CommandError("could not read \(url.path): \(error)")
        }
    }
}

/// Spaces out the requests to each site and pauses a site that stops answering.
/// The state is kept in locked files, so it holds across commands, also ones that run at the same time.
struct SiteGate: Sendable {
    struct State: Codable, Equatable {
        let site: String
        var nextStart: TimeInterval = 0
        var starts: [TimeInterval] = []
        var failures = 0
        var pausedUntil: TimeInterval?
        var reason: String?
    }

    /// How long a site is paused after the first, second and any further failure in a row.
    static let pauses: [TimeInterval] = [5 * 60, 30 * 60, 2 * 60 * 60]

    static let standard = Self(directory: SourceStore.defaultDirectory.appendingPathComponent("Sites", isDirectory: true))

    let directory: URL
    var now: @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    var sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }

    /// The part of the host that is shared by its subdomains, which often end up at the same server.
    static func site(of url: URL) -> String? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let labels = host.split(separator: ".")
        guard let last = labels.last, !host.contains(":"), Int(last) == nil else { return host }
        let hasSecondLevel = labels.count > 2 && last.count == 2 && labels[labels.count - 2].count <= 3 // like co.uk
        return labels.suffix(hasSecondLevel ? 3 : 2).joined(separator: ".")
    }

    /// Waits for the next free slot. Throws if the site is paused or got too many requests already.
    func enter(_ site: String, limits: SiteLimits) async throws {
        let now = now()
        let start = try update(site) { state in
            try checkPause(state)
            state.starts.removeAll { $0 <= now - SiteLimits.window }
            if state.starts.count >= limits.maxRequests {
                let free = state.starts.sorted()[state.starts.count - limits.maxRequests] + SiteLimits.window
                throw CommandError("\(site) already got \(limits.maxRequests) requests in 10 minutes, try again after \(Self.time(free))")
            }
            let start = max(now, state.nextStart)
            state.nextStart = start + limits.interval * .random(in: 1...1.5)
            state.starts.append(start)
            return start
        }
        guard start > now else { return }
        try await sleep(start - now)
        // another request may have failed in the meantime
        try update(site) { try checkPause($0) }
    }

    func succeeded(_ site: String) throws {
        try update(site) { state in
            guard !isPaused(state) else { return } // an older request that came back late
            (state.failures, state.pausedUntil, state.reason) = (0, nil, nil)
        }
    }

    /// Pauses the site and returns what to tell about it.
    func failed(_ site: String, reason: String) throws -> CommandError {
        try update(site) { state in
            if !isPaused(state) { // requests failing together count once
                state.pausedUntil = now() + Self.pauses[min(state.failures, Self.pauses.count - 1)]
                state.failures += 1
                state.reason = reason
            }
            return pauseError(state)
        }
    }

    func pausedSites() -> [State] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(State.self, from: Data(contentsOf: $0)) }
            .filter(isPaused)
            .sorted { $0.site < $1.site }
    }

    /// Forgets the failures and requests so far, for when they no longer count, like from another address.
    func resume(_ site: String) throws {
        try update(site) { $0 = .init(site: site) }
    }

    private func isPaused(_ state: State) -> Bool {
        state.pausedUntil.map { $0 > now() } ?? false
    }

    private func checkPause(_ state: State) throws {
        if isPaused(state) { throw pauseError(state) }
    }

    private func pauseError(_ state: State) -> CommandError {
        .init("\(state.site) is paused until \(Self.time(state.pausedUntil ?? 0)): \(state.reason ?? "it failed")")
    }

    private static func time(_ timestamp: TimeInterval) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: timestamp + 59)) // round up
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    /// Changes the state of a site while holding its lock. Nothing is saved if the body throws.
    private func update<T>(_ site: String, _ body: (inout State) throws -> T) throws -> T {
        guard let name = site.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: ".-"))) else {
            throw CommandError("invalid site: \(site)")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = open(directory.appendingPathComponent(name + ".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw CommandError("could not write to \(directory.path)") }
        defer { close(lock) } // also unlocks it
        guard flock(lock, LOCK_EX) == 0 else { throw CommandError("could not lock \(directory.path)") }

        let url = directory.appendingPathComponent(name + ".json")
        let old = (try? JSONDecoder().decode(State.self, from: Data(contentsOf: url))) ?? .init(site: site)
        var state = old
        let result = try body(&state)
        if state != old {
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
        }
        return result
    }
}

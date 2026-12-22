import Foundation

/// Makes the requests of a source: from the cache if possible, otherwise at a pace the site can live with.
actor SourceNetwork {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// Why requests failed, as sources only report that they did.
    private var problems: [String] = []

    private let gate: SiteGate
    private let limits: SiteLimits
    private let cache: ResponseCache
    private let refresh: Bool
    private let transport: Transport

    init(
        gate: SiteGate,
        limits: SiteLimits,
        cache: ResponseCache,
        refresh: Bool = false,
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }
    ) {
        self.gate = gate
        self.limits = limits
        self.cache = cache
        self.refresh = refresh
        self.transport = transport
    }

    /// Returns the problems since the last call.
    func takeProblems() -> [String] {
        defer { problems = [] }
        return problems
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let site = request.url.flatMap(SiteGate.site) else { return try await transport(request) }
        if !refresh, let cached = cache.response(for: request) { return cached }

        var request = request
        request.timeoutInterval = min(request.timeoutInterval, 30)
        if refresh {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }

        do {
            try await gate.enter(site, limits: limits)
        } catch {
            throw report(error)
        }

        let data: Data, response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch {
            guard let reason = Self.blockReason(for: error) else { throw report(error) }
            throw report(try gate.failed(site, reason: reason))
        }
        guard let http = response as? HTTPURLResponse else { return (data, response) }
        if let reason = Self.blockReason(for: http) {
            _ = report(try gate.failed(site, reason: reason))
        } else {
            try gate.succeeded(site)
            cache.store(data, http, for: request)
        }
        return (data, response)
    }

    private func report(_ error: any Error) -> any Error {
        let message = error.localizedDescription
        if !problems.contains(message) {
            problems.append(message)
        }
        return error
    }

    /// What a refused connection looks like. Being offline or failing to look up the name isn't the site's doing.
    private static func blockReason(for error: any Error) -> String? {
        switch (error as? URLError)?.code {
            case .timedOut: "timed out"
            case .cannotConnectToHost, .networkConnectionLost, .secureConnectionFailed: "closed the connection"
            default: nil
        }
    }

    private static func blockReason(for response: HTTPURLResponse) -> String? {
        let isCloudflare = response.value(forHTTPHeaderField: "Server")?.lowercased().hasPrefix("cloudflare") ?? false
        return switch response.statusCode {
            case 403 where isCloudflare, 503 where isCloudflare: "blocked by Cloudflare"
            case 403, 429: "answered with status \(response.statusCode)"
            default: nil
        }
    }
}

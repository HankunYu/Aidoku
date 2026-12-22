//
//  CompanionClient.swift
//  Aidoku
//

import Foundation

struct CompanionClient: Sendable {
    let configuration: CompanionConfiguration

    enum ClientError: LocalizedError {
        case server(status: Int, message: String?)

        var errorDescription: String? {
            switch self {
                case .server(let status, let message): "HTTP \(status)" + (message.map { ": \($0)" } ?? "")
            }
        }
    }

    private struct OperationList: Decodable {
        // decoded one by one, so an operation type from a newer relay doesn't block the others
        struct Item: Decodable {
            let operation: CompanionOperation?

            init(from decoder: any Decoder) throws {
                operation = try? CompanionOperation(from: decoder)
            }
        }

        let operations: [Item]
    }

    private struct OperationResult: Encodable {
        let status: String
        let message: String?
    }

    private struct ErrorResponse: Decodable {
        let error: String
    }

    func pendingOperations() async throws -> [CompanionOperation] {
        let data = try await send("GET", "v1/operations", query: "status=pending")
        return try JSONDecoder().decode(OperationList.self, from: data).operations.compactMap(\.operation)
    }

    /// Reports how an operation went. A nil failure means it succeeded.
    func report(_ operation: CompanionOperation, failure: String?) async throws {
        let result = OperationResult(status: failure == nil ? "done" : "failed", message: failure)
        _ = try await send("POST", "v1/operations/\(operation.id)/result", body: JSONEncoder().encode(result))
    }

    func upload(_ snapshot: CompanionSnapshot) async throws {
        _ = try await send("PUT", "v1/snapshot", body: JSONEncoder().encode(snapshot))
    }

    private func send(_ method: String, _ path: String, query: String? = nil, body: Data? = nil) async throws -> Data {
        var components = URLComponents(
            url: configuration.serverURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )
        components?.query = query
        guard let url = components?.url else { throw URLError(.badURL) }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer \(configuration.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ClientError.server(status: status, message: try? JSONDecoder().decode(ErrorResponse.self, from: data).error)
        }
        return data
    }
}

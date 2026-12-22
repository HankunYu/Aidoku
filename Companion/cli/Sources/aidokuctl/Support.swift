import Foundation

struct CommandError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

func printJSON(_ value: some Encodable, pretty: Bool) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if pretty {
        encoder.outputFormatting.insert(.prettyPrinted)
    }
    print(String(decoding: try encoder.encode(value), as: UTF8.self))
}

/// Formats a timestamp as a local calendar date. Core Data defaults from before 2000 count as unset.
func formatDate(_ timestamp: Double?) -> String? {
    guard let timestamp, timestamp > 946_684_800 else { return nil }
    let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: timestamp))
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
}

extension Collection {
    /// Nil if empty, so the field is left out of the output.
    var nonEmpty: Self? { isEmpty ? nil : self }
}

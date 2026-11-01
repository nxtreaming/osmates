import Foundation
import OSMatesDomain

// Escaped, so a terminal shows a guest's hidden characters as text and its strings forge no line (ADR-0102).
public enum CommandLineJSON {
    public static func document(_ value: some Encodable) throws -> Data {
        try encode(value, formatting: [.prettyPrinted, .sortedKeys])
    }

    // For JSON Lines and the error object.
    public static func line(_ value: some Encodable) throws -> Data {
        try encode(value, formatting: [.sortedKeys])
    }

    private static func encode(_ value: some Encodable, formatting: JSONEncoder.OutputFormatting) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = formatting
        encoder.dateEncodingStrategy = .iso8601
        return GuestText.escapedJSON(try encoder.encode(value))
    }
}

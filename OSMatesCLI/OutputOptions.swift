import ArgumentParser
import Foundation
import OSMatesDomain

struct OutputOptions: ParsableArguments {
    @Flag(help: "Print machine-readable JSON.")
    var json = false

    // C1, DEL and bidi controls from a guest go as \u escapes too, so a terminal shows them as text.
    func printJSON(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        FileHandle.standardOutput.write(GuestText.escapedJSON(try encoder.encode(value)) + Data("\n".utf8))
    }
}

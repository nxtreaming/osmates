import Foundation
import FoundationModels
import OSMatesApplication
import OSMatesDomain

// The model's three tools, each a few words, since every tool's definition takes part of the on-device model's context
// (ADR-0201). They read values the creator already holds and reach nothing outside the app.
struct ImagesTool: Tool {
    let name = "images"
    let description = "Lists the images OSMates makes machines from, with engines and defaults."
    let facts: MachineDraftFacts

    @Generable
    struct Arguments {
        var system: SystemFilter
    }

    @Generable
    enum SystemFilter {
        case all, linux, windows, macOS
    }

    func call(arguments: Arguments) async throws -> String {
        let system: GuestOperatingSystem? =
            switch arguments.system {
            case .all: nil
            case .linux: .linux
            case .windows: .windows
            case .macOS: .macOS
            }
        return facts.images(for: system)
    }
}

struct LimitsTool: Tool {
    let name = "limits"
    let description = "This Mac's CPUs, memory and disk for an image, and whether it has 3D."
    let facts: MachineDraftFacts

    @Generable
    struct Arguments {
        @Guide(description: "An image id from the images tool")
        var image: String
        var engine: DraftEngine?
    }

    func call(arguments: Arguments) async throws -> String {
        facts.limits(
            image: arguments.image.trimmingCharacters(in: .whitespacesAndNewlines), engine: arguments.engine?.engine)
    }
}

struct EditionTool: Tool {
    let name = "edition"
    let description = "This Mac's OSMates edition and how many machines it runs at once."
    let facts: MachineDraftFacts

    @Generable
    struct Arguments {}

    func call(arguments: Arguments) async throws -> String {
        facts.edition()
    }
}

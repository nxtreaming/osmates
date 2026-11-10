import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// `softwareupdate --list` as a macOS guest prints it to osmatesd: at most 32 items, each label one softwareupdate
// takes as an argument and never as an option, each title printable within its bound; and the update chosen of it
// is never of a higher major than the guest's (ADR-0103, ADR-0133).
enum SoftwareUpdateListingFuzz {
    static let target = FuzzTarget(
        name: "softwareupdate-listing", maximumSize: SoftwareUpdateListing.maximumBytes + 1024,
        tokens: [
            "* Label: ", "- Label: ", "\tTitle: ", ", Version: ", ", Size: ", "KiB", ", Recommended: YES",
            ", Action: restart", ", Action: shut down", "macOS 27.2-26B123", "27.2.1", "28.0", "\n", ", ",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let items = SoftwareUpdateListing.parse(Data(bytes))
        guard items.count <= SoftwareUpdateListing.maximumItems else {
            fatalError("softwareupdate-listing: more than \(SoftwareUpdateListing.maximumItems) items")
        }
        for item in items {
            guard SoftwareUpdateListing.isLabel(item.label) else {
                fatalError("softwareupdate-listing: a label softwareupdate could take as an option or that hides")
            }
            guard item.title.utf8.count <= SoftwareUpdateListing.maximumTitleBytes,
                !GuestText.hasControlCharacters(item.title)
            else { fatalError("softwareupdate-listing: a title past its bound or with control characters") }
        }
        guard let current = MacOSVersion("27.0.1") else { fatalError("softwareupdate-listing: no version") }
        let choice = MacOSUpdateChoice(items, current: current)
        if let version = choice.update?.version, version.major != current.major || version <= current {
            fatalError("softwareupdate-listing: chose \(version) over \(current)")
        }
        if choice.update?.restarts == false || choice.upgrade?.restarts == false {
            fatalError("softwareupdate-listing: chose an item that does not restart")
        }
    }

    static var seeds: [FuzzSeed] {
        func listing(_ lines: [String]) -> [UInt8] { Array(lines.joined(separator: "\n").utf8) }
        return [
            FuzzSeed(
                "this-mac",
                listing([
                    "Software Update Tool", "", "Finding available software",
                    "Software Update found the following new or updated software:",
                    "* Label: Command Line Tools for Xcode 27.2-27.2",
                    "\tTitle: Command Line Tools for Xcode 27.2, Version: 27.2, Size: 521120KiB, Recommended: YES, ",
                    "* Label: macOS 27.2.1-26B131",
                    "\tTitle: macOS 27.2.1, Version: 27.2.1, Size: 6065189KiB, Recommended: YES, Action: restart, ", "",
                ])),
            FuzzSeed("nothing", listing(["Software Update Tool", "", "No new software available.", ""])),
            FuzzSeed(
                "upgrade",
                listing([
                    "* Label: macOS 28.0-27A100",
                    "\tTitle: macOS 28, Version: 28.0, Recommended: YES, Action: restart, ",
                    "- Label: Background Security Improvement",
                    "\tTitle: Background Security Improvement, Action: restart, ", "",
                ])),
            FuzzSeed(
                "hostile",
                listing(
                    ["* Label: -all", "* Label: \(String(repeating: "a", count: 129))", "* Label: x\u{1B}[2J"]
                        + (1...33).map { "* Label: item \($0)\n\tTitle: t, Version: 27.\($0), Action: restart, " })),
        ]
    }
}

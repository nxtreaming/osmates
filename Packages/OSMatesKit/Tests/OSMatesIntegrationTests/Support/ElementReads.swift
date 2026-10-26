import Foundation
import OSMatesDomain

// A guest's controls read and acted on with the CLI, in Windows and macOS (ADR-0058, ADR-0081).
struct ElementRead {
    var tree: AccessibilityTree
    var roundTrip: Duration

    func summary(_ what: String) -> String {
        "\(what): \(tree.listed) listed of \(tree.walked) walked, scope \(tree.scope.rawValue), truncated "
            + "\(tree.truncation?.rawValue ?? "no"), \(tree.elapsed) in the guest, \(roundTrip) through the CLI."
    }
}

extension AccessibilityTree {
    // The elements of the first root whose app is `app`, up to the next root.
    func window(of app: String) -> ArraySlice<AccessibilityElement>? {
        guard
            let start = elements.firstIndex(where: {
                $0.depth == 0 && $0.app?.caseInsensitiveCompare(app) == .orderedSame
            })
        else { return nil }
        let end = elements[(start + 1)...].firstIndex { $0.depth == 0 } ?? elements.endIndex
        return elements[start..<end]
    }
}

extension IntegrationEnvironment {
    func elements(of name: String, _ options: [String] = []) throws -> ElementRead {
        let started = ContinuousClock.now
        let output = try Self.run(cli, ["vm", "elements", name, "--json"] + options)
        let tree = try JSONDecoder().decode(AccessibilityTree.self, from: Data(output.utf8))
        return ElementRead(tree: tree, roundTrip: ContinuousClock.now - started)
    }

    func act(_ name: String, _ ref: String, _ action: String, _ value: String? = nil) throws -> String {
        try Self.run(cli, ["vm", "act", name, ref, action] + (value.map { [$0] } ?? []))
    }

    // A line of OCR text inside an element's box.
    func reads(_ text: String, inside box: ElementBox, of name: String) throws -> Bool {
        try screenLines(of: name).contains { line in
            line.text.contains(text) && line.x >= box.x && line.y >= box.y && line.x + line.width <= box.x + box.width
                && line.y + line.height <= box.y + box.height
        }
    }
}

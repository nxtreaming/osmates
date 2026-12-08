import Foundation
import Testing

extension IntegrationEnvironment {
    // The screen, its text and its elements, attached when a check did not find what it looked for.
    func keepTheScreen(of name: String, as label: String) {
        let file = workDirectory.appending(path: "\(name)-\(label).png")
        if (try? run(cli, "vm", "screenshot", name, "--output", file.path)) != nil,
            let image = try? Data(contentsOf: file)
        {
            Attachment.record(image, named: "\(name)-\(label).png")
        }
        let reads = [("text", ["vm", "text", name]), ("elements", ["vm", "elements", name, "--scope", "screen"])]
        for (kind, arguments) in reads {
            let ended = try? Self.finished(cli, arguments)
            let said = ended.map { "exit \($0.status)\n\($0.output)\n\($0.errors)" } ?? "did not run"
            Attachment.record(said, named: "\(name)-\(label)-\(kind).txt")
        }
    }
}

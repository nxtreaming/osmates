import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// What osmatesd reads of the template for agents' set-up console, on from its last read: only whole lines that begin
// `OSMATES-TEMPLATE ` count, and failure words of printable ASCII within their limit (ADR-0162).
enum TemplateSealConsoleFuzz {
    static let target = FuzzTarget(
        name: "template-seal-console", maximumSize: 16 * ConsoleReading<TemplateSealReport>.lineLimit,
        tokens: [
            "OSMATES-TEMPLATE ", "sealed", "failed ", "failed", "\r\n", "\n", "\r", "machine-id: exit 1",
            "agent: exit 3", "\u{1B}[0m", "é", "[   12.345] ", " ",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let report = TemplateSealReport.readInPieces(bytes, target: "template-seal-console")
        let lines = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
        let prefix = TemplateSeal.consolePrefix
        if report.sealed, !lines.contains(where: { $0 == "\(prefix)sealed" }) {
            fatalError("template-seal-console: sealed without its own line")
        }
        if let failure = report.failure {
            guard lines.contains(where: { $0 == "\(prefix)failed" || $0.hasPrefix("\(prefix)failed ") }) else {
                fatalError("template-seal-console: a failure without its own line")
            }
            guard failure.count <= DesktopSetUpReport.failureLimit else {
                fatalError("template-seal-console: failure words past the limit")
            }
            guard failure.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else {
                fatalError("template-seal-console: failure words that are not printable ASCII")
            }
        }
    }

    static var seeds: [FuzzSeed] {
        let prefix = TemplateSeal.consolePrefix
        return [
            FuzzSeed(
                "sealed",
                Array(
                    ("Debian GNU/Linux 13 agent-linux hvc0\r\n\r\n\(prefix)sealed\r\n"
                        + "[   41.2] reboot: Power down\r\n").utf8)),
            FuzzSeed("failed", Array("[   30.7] cloud-init\r\n\(prefix)failed machine-id: exit 1\r\n".utf8)),
            FuzzSeed(
                "hostile",
                Array(
                    ("echo \(prefix)sealed\n\(prefix)sealed now\n \(prefix)sealed\n\(prefix)failed \u{1B}[31mred\n"
                        + "\(prefix)failed " + String(repeating: "x", count: 300) + "\n").utf8)),
        ]
    }
}

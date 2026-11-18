import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// What osmatesd reads of a desktop creation's console, on from its last read: only whole lines of the set-up count,
// a progress within 0 to 100, and failure words of printable ASCII within their limit (ADR-0136).
enum DesktopSetUpConsoleFuzz {
    static let target = FuzzTarget(
        name: "desktop-setup-console", maximumSize: 16 * ConsoleReading<DesktopSetUpReport>.lineLimit,
        tokens: [
            "OSMATES-DESKTOP ", "progress ", "installed", "failed ", "\r\n", "\n", "\r", "100", "999", "0",
            "install: exit 100", "\u{1B}[0m", "é", "[   12.345] ",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let report = DesktopSetUpReport.readInPieces(bytes, target: "desktop-setup-console")
        let console = String(decoding: bytes, as: UTF8.self)
        if let progress = report.progress, !(0...100).contains(progress) {
            fatalError("desktop-setup-console: a progress of \(progress)")
        }
        if let failure = report.failure {
            guard failure.count <= DesktopSetUpReport.failureLimit else {
                fatalError("desktop-setup-console: failure words past the limit")
            }
            guard failure.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else {
                fatalError("desktop-setup-console: failure words that are not printable ASCII")
            }
        }
        if report.installed, !console.contains("\(LinuxDesktop.consolePrefix)installed") {
            fatalError("desktop-setup-console: installed without its line")
        }
    }

    static var seeds: [FuzzSeed] {
        let prefix = LinuxDesktop.consolePrefix
        return [
            FuzzSeed(
                "progress",
                Array("[    3.1] cloud-init\r\n\(prefix)progress 0\r\nGet:1 deb\r\n\(prefix)progress 42\r\n".utf8)),
            FuzzSeed(
                "installed",
                Array("\(prefix)progress 99\r\n\(prefix)installed\r\n[  260.1] reboot: Power down\r\n".utf8)),
            FuzzSeed("failed", Array("\(prefix)progress 3\r\n\(prefix)failed install: exit 100\r\n".utf8)),
            FuzzSeed(
                "hostile",
                Array(
                    ("\(prefix)progress 250\n\(prefix)failed \u{1B}[31mred\n \(prefix)installed\n\(prefix)failed "
                        + String(repeating: "x", count: 300) + "\n").utf8)),
        ]
    }
}

import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// A machine's console as diagnostics keep it: its newest lines within a limit, escaped, redacted and put in the
// archive. The newest lines are the input's last bytes from a whole character; the member always goes in, with no
// image-like line left; and with personal details hidden, the Mac's home folder as a path is gone (ADR-0100, ADR-0103).
enum DiagnosticsTextFuzz {
    static let home = "/Users/janeappleseed"

    static let terms = RedactionTerms(
        host: HostTerms(
            home: home, userName: "janeappleseed", fullName: "Jane Appleseed", computerName: "Jane's MacBook Pro",
            localHostName: "Janes-MacBook-Pro"),
        machines: [
            RedactionTerms.Machine(names: ["dev"], hostNames: ["dev-box"]),
            RedactionTerms.Machine(names: ["win11"], hostNames: ["WIN11-PC"]),
        ],
        guestUsers: ["ana"], folders: ["\(home)/Projects/acme"],
        snapshots: [RedactionTerms.Snapshot(name: "before-tests", id: "6f1c0000")], namesKnown: true)

    static let target = FuzzTarget(
        name: "diagnostics-text", maximumSize: 16384,
        tokens: [
            home, "/Users/", "~/", "file://", "/System/Volumes/Data", "Projects/acme", "janeappleseed",
            "Jane Appleseed",
            "dev-box", "WIN11-PC", "before-tests", "iVBORw0KGgo", "data:image/png;base64,", "/9j/", "R0lGOD",
            "-----BEGIN OPENSSH PRIVATE KEY-----", "token=", "Bearer ", "192.168.64.2", "fe80::1", "52:54:00:12:34:56",
            "\r\n", "\u{1B}[", "é", "漢",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let hides = input.flag()
        let limit = 64 + Int(input.integer(UInt16.self)) % 4033
        let console = String(decoding: input.rest(), as: UTF8.self)
        let (kept, cut) = DiagnosticsText.newest(console, limit: limit)
        let all = Array(console.utf8)
        let suffix = Array(kept.utf8)
        guard all.suffix(suffix.count) == suffix[...] else {
            fatalError("diagnostics-text: the newest lines are not the console's last bytes")
        }
        guard !cut || suffix.count <= limit else { fatalError("diagnostics-text: newest lines past the limit") }
        guard suffix.first.map({ $0 & 0xC0 != 0x80 }) ?? true else {
            fatalError("diagnostics-text: the newest lines start within a character")
        }
        var redaction = Redaction(terms: terms, hidesPersonalDetails: hides)
        let redacted = redaction.apply(DiagnosticsText.lines(kept))
        let member: DiagnosticsArchive.Member
        do {
            member = try DiagnosticsArchive.member(
                DiagnosticsEntry(
                    path: "machines/6F1C0000-0000-0000-0000-000000000001/console.log", part: .machines,
                    about: "the end of the machine's console", text: redacted))
        } catch {
            fatalError("diagnostics-text: the console's member is refused: \(error)")
        }
        let cleaned = ImageMarkers.cleaned(lines: redacted).text
        guard member.size == cleaned.utf8.count else { fatalError("diagnostics-text: a member of another size") }
        guard cleaned.split(separator: "\n").allSatisfy({ ImageMarkers.finding(inLine: $0) == nil }) else {
            fatalError("diagnostics-text: an image-like line left in")
        }
        if hides {
            checkHome(in: cleaned)
        }
    }

    // The home folder followed by `/` or by what ends a path, as Redaction takes a whole occurrence.
    static func checkHome(in text: String) {
        let ends = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`,;:)]}>|<\\/"))
        var rest = text[...]
        while let range = rest.range(of: home) {
            let next = rest[range.upperBound...].unicodeScalars.first
            if next.map(ends.contains) ?? true {
                fatalError("diagnostics-text: the home folder is left in")
            }
            rest = rest[range.upperBound...]
        }
    }

    static func program(hides: Bool, limit: Int = 4096, _ console: String) -> [UInt8] {
        var program = FuzzProgram()
        program.flag(hides)
        program.integer(UInt16(limit - 64))
        program.rest(Array(console.utf8))
        return program.bytes
    }

    static var seeds: [FuzzSeed] {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg=="
        return [
            FuzzSeed("png", program(hides: false, "[    1.000] boot\nscreenshot \(png)\n[    2.000] done\n")),
            FuzzSeed(
                "private-key",
                program(
                    hides: false,
                    "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n-----END OPENSSH PRIVATE KEY-----\n"
                )),
            FuzzSeed(
                "home",
                program(
                    hides: true,
                    "open \(home)/Projects/acme/a.c\nfile://\(home)/Library/Logs\n~/Desktop/x\n\(home)\n")),
            FuzzSeed(
                "addresses",
                program(hides: true, "dev-box got 192.168.64.2 and fe80::5054:ff:fe12:3456 on 52:54:00:12:34:56\n")),
            FuzzSeed("long-last-line", program(hides: false, limit: 65, String(repeating: "é", count: 400))),
        ]
    }
}

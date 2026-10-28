import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

@Suite struct DiagnosticsArchiveTests {
    static let date = Date(timeIntervalSince1970: 1_793_170_992)
    static let zone = TimeZone(identifier: "Asia/Ho_Chi_Minh") ?? .gmt

    static func archive(_ entries: [DiagnosticsEntry]) throws -> Data {
        var archive = DiagnosticsArchive(folder: "OSMates-Diagnostics-x", date: date, timeZone: zone)
        for entry in entries {
            try archive.add(entry)
        }
        return archive.data()
    }

    static let entries = [
        DiagnosticsEntry(path: "manifest.json", part: nil, about: "m", text: #"{"format" : 1}"#),
        DiagnosticsEntry(
            path: "logs/osmates.log", part: .logs, about: "l",
            text: String(repeating: "2026-10-28T07:06:08.200Z osmatesd[512] storage notice: ok\n", count: 200)),
        DiagnosticsEntry(path: "audit.jsonl", part: .audit, about: "a", text: #"{"file":"f","line":1,"text":"t"}"#),
    ]

    @Test func readsBackByItsCentralDirectory() throws {
        let reader = try ZipReader(try Self.archive(Self.entries))
        #expect(
            reader.entries.map(\.name) == [
                "OSMates-Diagnostics-x/manifest.json", "OSMates-Diagnostics-x/logs/osmates.log",
                "OSMates-Diagnostics-x/audit.jsonl",
            ])
        #expect(reader.entries.allSatisfy { $0.flags == 0x0800 })
        #expect(reader.entries[1].method == 8, "a log deflates")
        for (entry, written) in zip(reader.entries, Self.entries) {
            #expect(entry.text == written.text)
        }
    }

    @Test func givesTheSameBytesTwice() throws {
        #expect(try Self.archive(Self.entries) == Self.archive(Self.entries))
    }

    @Test(.timeLimit(.minutes(1))) func passesUnzipsTest() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "diagnostics-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: file) }
        try Self.archive(Self.entries).write(to: file)
        let unzip = Process()
        unzip.executableURL = URL(filePath: "/usr/bin/unzip")
        unzip.arguments = ["-tq", file.path]
        unzip.standardOutput = FileHandle.nullDevice
        try unzip.run()
        unzip.waitUntilExit()
        #expect(unzip.terminationStatus == 0)
    }

    @Test func refusesNamesOutsideItsRule() {
        for name in ["../x.log", "/x.log", "a/./b.log", "x.png", "x.zip", "x", "ü.log", "a//b.log", "a b.log"] {
            #expect(!DiagnosticsArchive.isAllowedName(name), "\(name)")
            #expect(throws: DiagnosticsArchiveError.name(name)) {
                try DiagnosticsArchive.member(DiagnosticsEntry(path: name, part: nil, about: "", text: "x"))
            }
        }
        for name in ["manifest.json", "machines/1A2B/console.log", "reports/crash-OSMatesWorker-2026.ips"] {
            #expect(DiagnosticsArchive.isAllowedName(name), "\(name)")
        }
    }

    @Test func refusesWhatIsNotText() {
        for text in ["a\u{0}b", "escape \u{1B}[0m"] {
            #expect(throws: DiagnosticsArchiveError.self) {
                try DiagnosticsArchive.member(DiagnosticsEntry(path: "x.log", part: nil, about: "", text: text))
            }
        }
        #expect(DiagnosticsArchive.notText([0x41, 0x00]) == "it holds the control byte 0x00")
        #expect(DiagnosticsArchive.notText([0x41, 0xC3]) == "it is not UTF-8")
        #expect(DiagnosticsArchive.notText(Array("tab\tline\r\n".utf8)) == nil)
    }

    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array(repeating: 0x2A, count: 60))

    @Test func replacesALineThatLooksLikeAnImage() throws {
        let line = "data:image/png;base64," + Self.png.base64EncodedString()
        let member = try DiagnosticsArchive.member(
            DiagnosticsEntry(path: "logs/osmates.log", part: .logs, about: "", text: "before\n\(line)\nafter"))
        #expect(member.replaced == ["PNG": 1])
        var archive = DiagnosticsArchive(folder: "f", date: Self.date, timeZone: Self.zone)
        try archive.add(member)
        let text = try #require(try ZipReader(archive.data()).text("logs/osmates.log"))
        #expect(text == "before\n[line left out: looked like PNG]\nafter")

        let lines = try DiagnosticsArchive.member(
            DiagnosticsEntry(
                path: "audit.jsonl", part: .audit, about: "", text: "{}\n" + Self.png.base64EncodedString()))
        var second = DiagnosticsArchive(folder: "f", date: Self.date, timeZone: Self.zone)
        try second.add(lines)
        #expect(try ZipReader(second.data()).text("audit.jsonl") == "{}\n" + #"{"leftOut":"looked like PNG"}"#)
    }

    @Test func refusesAJSONEntryThatStillLooksLikeAnImage() {
        let text = #"{"screen" : ""# + Self.png.base64EncodedString() + #""}"#
        #expect(throws: DiagnosticsArchiveError.image("machines/x/machine.json", "PNG")) {
            try DiagnosticsArchive.member(
                DiagnosticsEntry(path: "machines/x/machine.json", part: .machines, about: "", text: text))
        }
    }

    @Test func storesWhatDoesNotGetSmaller() throws {
        let member = try DiagnosticsArchive.member(DiagnosticsEntry(path: "x.txt", part: nil, about: "", text: "ab"))
        var archive = DiagnosticsArchive(folder: "f", date: Self.date, timeZone: Self.zone)
        try archive.add(member)
        let zip = try ZipReader(archive.data())
        #expect(zip.entries.first?.method == 0 && zip.entries.first?.text == "ab")
    }
}

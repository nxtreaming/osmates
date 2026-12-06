import Foundation
import OSMatesApplication
import Testing

@testable import OSMatesPlatform

// No name reaches bsdtar as an option, an archive to copy in or a folder to change to.
extension HostFilesFromGuestTests {
    static let secret = Data("outside the folder".utf8)

    // A folder named as tar's option to pack the paths a file lists, beside a list that names a file outside it.
    func plantFilesFromList() throws -> URL {
        try Self.secret.write(to: try folder("outside").appending(path: "secret.txt"))
        try write(root.appending(path: "outside/secret.txt").path + "\n", to: "src/list")
        try write("a", to: "src/--files-from=list/a.txt")
        return root.appending(path: "src/--files-from=list")
    }

    // Its entries as bsdtar lists them, and its bytes.
    func listing(_ archive: any HostByteSource) async throws -> (entries: [String], bytes: Data) {
        var bytes = Data()
        while let data = try await archive.read(upTo: 65536) {
            bytes.append(data)
        }
        _ = try await archive.finish()
        let list = Process()
        list.executableURL = URL(filePath: "/usr/bin/tar")
        list.arguments = ["-t", "-f", "-"]
        list.environment = ["LC_ALL": "en_US.UTF-8"]
        let input = Pipe()
        let output = Pipe()
        list.standardInput = input
        list.standardOutput = output
        try list.run()
        try input.fileHandleForWriting.write(contentsOf: bytes)
        try input.fileHandleForWriting.close()
        let names = output.fileHandleForReading.readDataToEndOfFile()
        list.waitUntilExit()
        try #require(list.terminationStatus == 0)
        return (String(decoding: names, as: UTF8.self).split(separator: "\n").map(String.init).sorted(), bytes)
    }

    @Test func archivesAFolderNamedLikeAnOptionAsItself() async throws {
        defer { cleanUp() }
        let folder = try plantFilesFromList()

        for name in ["--files-from=list", "proj"] {
            let (entries, bytes) = try await listing(try files.archive(folder.path, as: name))
            #expect(entries == ["\(name)/", "\(name)/a.txt"])
            #expect(bytes.range(of: Self.secret) == nil)
        }
    }

    // bsdtar's patterns are POSIX basic expressions: \( would group. Its listing writes a backslash as two.
    @Test func renamesAFolderWhoseNameHoldsPatternCharacters() async throws {
        defer { cleanUp() }
        let original = #"a(1){2}+?|.*[x]^$\b"#
        try write("a", to: "src/\(original)/a.txt")
        let folder = root.appending(path: "src/\(original)").path

        let renamed = try await listing(try files.archive(folder, as: "proj"))
        try await unpack(try files.archive(folder, as: original), into: root.appending(path: "kept").path)

        #expect(renamed.entries == ["proj/", "proj/a.txt"])
        #expect(try files.contents(of: root.appending(path: "kept").path) == [original])
        #expect(try files.contents(of: root.appending(path: "kept/\(original)").path) == ["a.txt"])
    }

    @Test func archivesItemsNamedLikeOptionsAsThemselves() async throws {
        defer { cleanUp() }
        let folder = try plantFilesFromList()
        try write("c", to: "src/-C")
        try write("at", to: "src/@x.tar")
        try GuestCopyFixtures.tar(["-C", root.appending(path: "outside").path, "secret.txt"])
            .write(to: root.appending(path: "src/x.tar"))
        let items = [folder.path, root.appending(path: "src/-C").path, root.appending(path: "src/@x.tar").path]

        let (entries, bytes) = try await listing(try files.archive(items: items, under: "n"))

        #expect(entries == ["n/--files-from=list/", "n/--files-from=list/a.txt", "n/-C", "n/@x.tar"])
        #expect(bytes.range(of: Self.secret) == nil)
    }

    // A person may pull a folder so named: it lands as itself and goes back as itself.
    @Test func aPulledFolderNamedLikeAnOptionGoesBackAsItself() async throws {
        defer { cleanUp() }
        try write("a", to: "guest/a.txt")
        try Self.secret.write(to: try folder("outside").appending(path: "secret.txt"))
        try write(root.appending(path: "outside/secret.txt").path + "\n", to: "mac/list")
        let pulled = root.appending(path: "mac/--files-from=list")
        try await extract(try stream(of: "guest"), into: pulled)

        let (entries, bytes) = try await listing(try files.archive(pulled.path, as: "copy"))

        #expect(entries == ["copy/", "copy/a.txt"])
        #expect(bytes.range(of: Self.secret) == nil)
    }

    // bsdtar lets nothing escape the substitutions' delimiter.
    @Test func refusesANameHoldingTheDelimiter() throws {
        defer { cleanUp() }
        let odd = try folder("src/a\u{1}b")
        let plain = try folder("src/c")

        #expect(throws: HostFileError.self) { try files.archive(odd.path, as: "proj") }
        #expect(throws: HostFileError.self) { try files.archive(plain.path, as: "x\u{1}R") }
        #expect(throws: HostFileError.self) { try files.archive(items: [odd.path], under: "n\u{1}") }
    }
}

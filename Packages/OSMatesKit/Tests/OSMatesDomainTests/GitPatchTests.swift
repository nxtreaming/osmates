import Foundation
import Testing

@testable import OSMatesDomain

// The patch the host writes from bytes, in git's format (ADR-0082 point 9). Platform tests apply it with git.
@Suite struct GitPatchTests {
    // Blob names of git's, for the sides the tests give.
    static let empty = "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"

    func side(_ text: String, _ mode: GitFileMode = .regular, name: String = "1111111111111111111111111111111111111111")
        -> GitPatchSide
    {
        GitPatchSide(mode: mode, content: Array(text.utf8), name: name)
    }

    func text(_ file: GitPatchFile, format: GitObjectFormat = .sha1) throws -> String {
        String(decoding: try GitPatch.section(file, format: format), as: UTF8.self)
    }

    @Test func writesAnAddedFile() throws {
        let patch = try text(
            GitPatchFile(
                path: "src/new.c", old: nil, new: side("int a;\nint b;\n", name: String(repeating: "a", count: 40))))
        #expect(
            patch == """
                diff --git a/src/new.c b/src/new.c
                new file mode 100644
                index 0000000000000000000000000000000000000000..\(String(repeating: "a", count: 40))
                --- /dev/null
                +++ b/src/new.c
                @@ -0,0 +1,2 @@
                +int a;
                +int b;

                """)
    }

    @Test func writesAModifiedAndADeletedFile() throws {
        let old = side("one\ntwo\nthree\n", name: String(repeating: "1", count: 40))
        let new = side("one\n2\nthree\n", name: String(repeating: "2", count: 40))
        let modified = try text(GitPatchFile(path: "a.txt", old: old, new: new))
        #expect(
            modified == """
                diff --git a/a.txt b/a.txt
                index \(old.name)..\(new.name) 100644
                --- a/a.txt
                +++ b/a.txt
                @@ -1,3 +1,3 @@
                 one
                -two
                +2
                 three

                """)
        let deleted = try text(GitPatchFile(path: "a.txt", old: old, new: nil))
        #expect(
            deleted.hasPrefix(
                "diff --git a/a.txt b/a.txt\ndeleted file mode 100644\nindex \(old.name)..\(String(repeating: "0", count: 40))\n--- a/a.txt\n+++ /dev/null\n@@ -1,3 +0,0 @@\n-one\n"
            ))
    }

    @Test func marksAMissingFinalNewlineOnEitherSide() throws {
        let patch = try text(
            GitPatchFile(
                path: "a", old: side("x\ny", name: String(repeating: "1", count: 40)),
                new: side("x\nz", name: String(repeating: "2", count: 40))))
        #expect(
            patch.hasSuffix("@@ -1,2 +1,2 @@\n x\n-y\n\\ No newline at end of file\n+z\n\\ No newline at end of file\n")
        )
    }

    @Test func writesAModeChangeAlone() throws {
        let name = String(repeating: "3", count: 40)
        let patch = try text(
            GitPatchFile(path: "run.sh", old: side("echo\n", name: name), new: side("echo\n", .executable, name: name)))
        #expect(patch == "diff --git a/run.sh b/run.sh\nold mode 100644\nnew mode 100755\n")
    }

    @Test func writesLinksAndALinkThatBecameAFile() throws {
        let link = GitPatchSide(
            mode: .link, content: Array("../README.md".utf8), name: String(repeating: "4", count: 40))
        let added = try text(GitPatchFile(path: "docs/link", old: nil, new: link))
        #expect(
            added.contains("new file mode 120000\n") && added.hasSuffix("+../README.md\n\\ No newline at end of file\n")
        )
        let file = side("a file now\n", name: String(repeating: "5", count: 40))
        let changed = try text(GitPatchFile(path: "docs/link", old: link, new: file))
        let sections = changed.components(separatedBy: "diff --git ").filter { !$0.isEmpty }
        #expect(sections.count == 2)
        #expect(sections[0].contains("deleted file mode 120000") && sections[1].contains("new file mode 100644"))
    }

    @Test func writesAnEmptyNewFileWithItsBlobName() throws {
        let patch = try text(GitPatchFile(path: "empty", old: nil, new: side("", name: Self.empty)))
        #expect(
            patch
                == "diff --git a/empty b/empty\nnew file mode 100644\nindex 0000000000000000000000000000000000000000..\(Self.empty)\n"
        )
    }

    @Test func writesBinaryLiteralsBothWays() throws {
        let old: [UInt8] = [0, 1, 2, 3, 255, 0]
        let new: [UInt8] = Array((0..<300).map { UInt8($0 % 7) }) + [0]
        let patch = try GitPatch.section(
            GitPatchFile(
                path: "image.png",
                old: GitPatchSide(mode: .regular, content: old, name: String(repeating: "6", count: 40)),
                new: GitPatchSide(mode: .regular, content: new, name: String(repeating: "7", count: 40))),
            format: .sha1)
        let lines = String(decoding: patch, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        let start = try #require(lines.firstIndex(of: "GIT binary patch"))
        #expect(lines[start + 1] == "literal \(new.count)")
        let forwardEnd = try #require(lines[(start + 2)...].firstIndex(of: ""))
        #expect(try Self.inflate(lines[(start + 2)..<forwardEnd]) == new)
        #expect(lines[forwardEnd + 1] == "literal \(old.count)")
        let reverseEnd = try #require(lines[(forwardEnd + 2)...].firstIndex(of: ""))
        #expect(try Self.inflate(lines[(forwardEnd + 2)..<reverseEnd]) == old)
    }

    // git's apply: base85 lines into zlib's stream, which holds raw DEFLATE between its header and its Adler-32.
    static func inflate(_ lines: ArraySlice<Substring>) throws -> [UInt8] {
        var stream: [UInt8] = []
        for line in lines {
            stream += try #require(Base85.decodeLine(Array(line.utf8)[...]))
        }
        #expect(stream.prefix(2) == [0x78, 0x9C])
        let deflated = Data(stream.dropFirst(2).dropLast(4))
        let data = try (deflated as NSData).decompressed(using: .zlib) as Data
        let checksum = GitPatch.adler32(Array(data))
        #expect(Array(stream.suffix(4)) == [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: checksum >> UInt32($0)) })
        return Array(data)
    }

    @Test func quotesNamesAsGitDoes() throws {
        #expect(GitPatch.quoted("plain/name.c") == Array("plain/name.c".utf8))
        #expect(String(decoding: GitPatch.quoted("a\"b\\c\nd"), as: UTF8.self) == #""a\"b\\c\nd""#)
        #expect(String(decoding: GitPatch.quoted("Tài liệu"), as: UTF8.self) == #""T\303\240i li\341\273\207u""#)
        let patch = try text(
            GitPatchFile(path: "a b", old: nil, new: side("x\n", name: String(repeating: "8", count: 40))))
        #expect(patch.contains("diff --git a/a b b/a b\n") && patch.contains("+++ b/a b\t\n"))
    }

    @Test func keepsLineEndingsAndOtherEncodingsByteForByte() throws {
        let old: [UInt8] = Array("one\r\ncaf".utf8) + [0xE9] + Array("\r\n".utf8)
        let new: [UInt8] = Array("one\r\ncaf".utf8) + [0xE9, 0xFF] + Array("\r\n".utf8)
        let patch = try GitPatch.section(
            GitPatchFile(
                path: "latin1.txt",
                old: GitPatchSide(mode: .regular, content: old, name: String(repeating: "1", count: 40)),
                new: GitPatchSide(mode: .regular, content: new, name: String(repeating: "2", count: 40))),
            format: .sha1)
        let body = Array(patch.drop { $0 != UInt8(ascii: "@") })
        #expect(body.contains(subsequence: [UInt8(ascii: "-")] + Array("caf".utf8) + [0xE9, 0x0D, 0x0A]))
        #expect(body.contains(subsequence: [UInt8(ascii: "+")] + Array("caf".utf8) + [0xE9, 0xFF, 0x0D, 0x0A]))
        #expect(body.contains(subsequence: Array(" one\r\n".utf8)))
    }

    @Test func namesSHA256Objects() throws {
        let name = String(repeating: "c", count: 64)
        let patch = try text(GitPatchFile(path: "a", old: nil, new: side("x\n", name: name)), format: .sha256)
        #expect(patch.contains("index \(String(repeating: "0", count: 64))..\(name)\n"))
    }

    // Each file's section stands alone, so a patch streamed a file at a time is the patch written whole.
    @Test func streamsAFileAtATime() throws {
        let files = (0..<3).map { index in
            GitPatchFile(
                path: "f\(index)", old: side("a\n", name: String(repeating: "1", count: 40)),
                new: side("b\(index)\n", name: String(repeating: "\(index + 2)", count: 40)))
        }
        var streamed: [UInt8] = []
        for file in files {
            streamed += try GitPatch.section(file, format: .sha1)
        }
        let whole = try files.flatMap { try GitPatch.section($0, format: .sha1) }
        #expect(streamed == whole)
    }
}

@Suite struct Base85Tests {
    // `git diff --binary` of a file with NULs, from git 2.54.0: the forward and reverse literals' lines.
    static let forward = [
        "zcmWlO!3}^Q5CnN!#TH-_+R34y7YHQWCWh`kUXz(Q!Wp7A857ql?Me5J+MNS*N7l><",
        "VejRZ#8LY2PC_yP6)~ec)Z9mi#8e0GW",
    ]
    static let reverse = ["ScmZ={aAHWx%u6h)<N^Q?NCOi9"]

    @Test func decodesAndEncodesGitsLines() throws {
        for (lines, original) in [
            (Self.forward, "A\0B\0binary changed, longer than fifty two bytes so that it takes two lines\n"),
            (Self.reverse, "A\0B\0binary\n"),
        ] {
            var stream: [UInt8] = []
            for line in lines {
                stream += try #require(Base85.decodeLine(Array(line.utf8)[...]))
            }
            #expect(String(decoding: Base85.lines(stream), as: UTF8.self) == lines.map { $0 + "\n" }.joined())
            let inflated =
                try (Data(stream.dropFirst(2).dropLast(4)) as NSData).decompressed(using: .zlib) as Data
            #expect(inflated == Data(original.utf8))
            #expect(
                Array(stream.suffix(4))
                    == [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: GitPatch.adler32(Array(inflated)) >> UInt32($0)) }
            )
        }
    }

    @Test func countsEachLinesBytesWithALetter() {
        let bytes = [UInt8](repeating: 7, count: 52 + 27)
        let lines = String(decoding: Base85.lines(bytes), as: UTF8.self).split(separator: "\n")
        #expect(lines.map(\.first) == ["z", "a"])
        #expect(lines[0].count == 1 + 65 && lines[1].count == 1 + 35)
        #expect(String(decoding: Base85.lines([1]), as: UTF8.self).first == "A")
        #expect(String(decoding: Base85.lines([UInt8](repeating: 1, count: 26)), as: UTF8.self).first == "Z")
        #expect(Base85.decodeLine(Array("A00000".utf8)[...]) == [0])
        #expect(Base85.decodeLine(Array("A0000".utf8)[...]) == nil)
    }

    @Test func wrapsAnEmptyStreamAsZlibDoes() throws {
        #expect(try GitPatch.zlib([]) == [0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01])
        #expect(GitPatch.adler32(Array("Wikipedia".utf8)) == 0x11E6_0398)
    }
}

extension Array where Element == UInt8 {
    func contains(subsequence: [UInt8]) -> Bool {
        guard !subsequence.isEmpty, subsequence.count <= count else { return subsequence.isEmpty }
        return (0...(count - subsequence.count)).contains {
            self[$0..<$0 + subsequence.count].elementsEqual(subsequence)
        }
    }
}

// git's apply reads a line of base85 back so: nil when it is not one.
extension Base85 {
    static func decodeLine(_ line: ArraySlice<UInt8>) -> [UInt8]? {
        guard let first = line.first else { return nil }
        let count: Int
        switch first {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): count = Int(first - UInt8(ascii: "A")) + 1
        case UInt8(ascii: "a")...UInt8(ascii: "z"): count = Int(first - UInt8(ascii: "a")) + 27
        default: return nil
        }
        let characters = line.dropFirst()
        guard characters.count == (count + 3) / 4 * 5 else { return nil }
        var bytes: [UInt8] = []
        var index = characters.startIndex
        while index < characters.endIndex {
            var value: UInt64 = 0
            for offset in 0..<5 {
                guard let digit = alphabet.firstIndex(of: characters[index + offset]) else { return nil }
                value = value * 85 + UInt64(digit)
            }
            guard value <= UInt64(UInt32.max) else { return nil }
            for shift in stride(from: 24, through: 0, by: -8) {
                bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
            }
            index += 5
        }
        return Array(bytes.prefix(count))
    }
}

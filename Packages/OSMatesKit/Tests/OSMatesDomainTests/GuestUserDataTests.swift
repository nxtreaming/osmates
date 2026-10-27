import Foundation
import Testing

@testable import OSMatesDomain

// User-data is taken as cloud-init reads it, and gzip is inflated on the Mac (ADR-0090).
@Suite struct GuestUserDataTests {
    @Test(arguments: [
        ("#cloud-config\nhostname: a\n", GuestUserData.Kind.cloudConfig),
        ("  \n#CLOUD-CONFIG\n", .cloudConfig),
        ("#!/bin/sh\necho hi\n", .script),
        ("#include\nhttps://example.com/a\n", .include),
        ("#include-once\nhttps://example.com/a\n", .includeOnce),
        ("#cloud-boothook\n#!/bin/sh\n", .boothook),
        ("## template: jinja\n#cloud-config\n", .jinja),
        ("#cloud-config-archive\n- type: text/cloud-config\n", .archive),
        ("#part-handler\n", .partHandler),
        ("#cloud-config-jsonp\n[]\n", .jsonPatch),
        ("Content-Type: multipart/mixed; boundary=\"b\"\nMIME-Version: 1.0\n\n--b--\n", .mime),
    ])
    func typesContentByItsFirstLine(text: String, kind: GuestUserData.Kind) throws {
        let data = try GuestUserData(Data(text.utf8))
        #expect(data.kind == kind && !data.wasCompressed)
    }

    @Test func inflatesGzipAndTypesWhatItHolds() throws {
        for (text, kind) in [
            ("#cloud-config\n", GuestUserData.Kind.cloudConfig), ("MIME-Version: 1.0\n\n", .mime),
            ("#!/bin/sh\n", .script),
        ] {
            let data = try GuestUserData(try Self.gzip(Data(text.utf8)))
            #expect(data.kind == kind && data.wasCompressed && data.content == Data(text.utf8))
        }
        #expect(throws: MachineRequestProblem.Reason.userDataUnknownType) {
            try GuestUserData(try Self.gzip(Data("hello".utf8)))
        }
    }

    @Test func refusesGzipThatLies() throws {
        var lying = try Self.gzip(Data("#cloud-config\n".utf8))
        lying.replaceSubrange(lying.count - 4..<lying.count, with: [0, 0, 0x20, 0])
        #expect(throws: MachineRequestProblem.Reason.userDataTooLarge(maximum: 1 << 20)) { try GuestUserData(lying) }
        var length = try Self.gzip(Data("#cloud-config\n".utf8))
        length[length.count - 4] &+= 1
        #expect(
            throws: MachineRequestProblem.Reason.userDataCompression("its length or CRC-32 does not match its trailer")
        ) {
            try GuestUserData(length)
        }
        var crc = try Self.gzip(Data("#cloud-config\n".utf8))
        crc[crc.count - 8] ^= 0xFF
        #expect(
            throws: MachineRequestProblem.Reason.userDataCompression("its length or CRC-32 does not match its trailer")
        ) {
            try GuestUserData(crc)
        }
        let two = try Self.gzip(Data("#cloud-config\n".utf8)) + Self.gzip(Data("#cloud-config\n".utf8))
        #expect(throws: MachineRequestProblem.Reason.userDataCompression("it has more than one member")) {
            try GuestUserData(two)
        }
    }

    // A small file can inflate to much more than its trailer says; inflating stops past 1 MiB.
    @Test func stopsInflatingPastTheLimit() throws {
        var bomb = try Self.gzip(Data("#cloud-config\n".utf8) + Data(repeating: 0x20, count: 64 << 20))
        #expect(bomb.count < 1 << 20)
        bomb.replaceSubrange(bomb.count - 4..<bomb.count, with: [0x10, 0, 0, 0])
        #expect(throws: MachineRequestProblem.Reason.userDataTooLarge(maximum: 1 << 20)) { try GuestUserData(bomb) }
        var cut = try Self.gzip(Data("#cloud-config\nhostname: web\n".utf8))
        cut.removeSubrange(cut.count - 12..<cut.count - 8)
        #expect(throws: MachineRequestProblem.Reason.userDataCompression("its deflate stream does not decode")) {
            try GuestUserData(cut)
        }
    }

    @Test func refusesWhatCloudInitWouldIgnore() {
        #expect(throws: MachineRequestProblem.Reason.userDataUnknownType) { try GuestUserData(Data()) }
        #expect(throws: MachineRequestProblem.Reason.userDataTooLarge(maximum: 1 << 20)) {
            try GuestUserData(Data("#!/bin/sh\n".utf8) + Data(repeating: 0x20, count: 1 << 20))
        }
        #expect(throws: MachineRequestProblem.Reason.userDataNotText) {
            try GuestUserData(Data([0x23, 0x21, 0xFF, 0xFE]))
        }
        #expect(throws: MachineRequestProblem.Reason.userDataUnknownType) { try GuestUserData(Data("hello".utf8)) }
    }

    @Test func partIsBase64OfTheContent() throws {
        let data = try GuestUserData(Data("#cloud-config\nhostname: web\n".utf8))
        let part = data.part()
        #expect(
            part.hasPrefix(
                "Content-Type: text/plain; charset=\"utf-8\"\nMIME-Version: 1.0\nContent-Transfer-Encoding: base64\n\n")
        )
        let body = try #require(part.components(separatedBy: "\n\n").last)
        #expect(Data(base64Encoded: body, options: .ignoreUnknownCharacters) == data.content)
    }

    @Test func decodingChecksTheContentAgain() throws {
        let data = try GuestUserData(Data("#cloud-config\n".utf8))
        #expect(try JSONDecoder().decode(GuestUserData.self, from: JSONEncoder().encode(data)) == data)
        let forged = Data(#"{"content":"aGVsbG8=","wasCompressed":false}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(GuestUserData.self, from: forged) }
    }

    // gzip(1) writes one member.
    static func gzip(_ data: Data) throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-gzip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "user-data")
        try data.write(to: file)
        let gzip = Process()
        gzip.executableURL = URL(filePath: "/usr/bin/gzip")
        gzip.arguments = ["-n", file.path]
        try gzip.run()
        gzip.waitUntilExit()
        return try Data(contentsOf: folder.appending(path: "user-data.gz"))
    }
}

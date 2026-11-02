import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// The person's or an MCP client's user-data, gzip among it, as `osmates` and `osmates mcp` take it: what is taken is
// at most 1 MiB, of the kind its content says, reads back from a request's JSON, and goes in the seed as itself or in
// base64 (ADR-0090, ADR-0103).
enum UserDataFuzz {
    static let target = FuzzTarget(
        name: "user-data", maximumSize: 65536,
        words: [0, 1, 0x1F8B, 0xFFFF, UInt64(GuestUserData.maximumSize)],
        tokens: [
            "#cloud-config", "#cloud-config-archive", "#!", "#include", "#include-once", "## template: jinja",
            "#part-handler", "#cloud-boothook", "MIME-Version: 1.0", "Content-Type: multipart/mixed; boundary=", "--",
        ].map { Array($0.utf8) } + [[0x1F, 0x8B, 0x08]],
        seeds: seeds
    ) { bytes in
        guard let data = try? GuestUserData(Data(bytes)) else { return }
        guard data.content.count <= GuestUserData.maximumSize else { fatalError("user-data: content past 1 MiB") }
        guard let again = try? GuestUserData(content: data.content), again.kind == data.kind else {
            fatalError("user-data: its content alone reads as another kind")
        }
        guard let encoded = try? JSONEncoder().encode(data),
            (try? JSONDecoder().decode(GuestUserData.self, from: encoded)) == data
        else { fatalError("user-data: a request's JSON does not read back") }
        if data.kind != .mime {
            let base64 = data.content.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
            guard data.part().contains(base64) else { fatalError("user-data: a part that is not its base64") }
        }
    }

    // RFC 1952 with stored deflate blocks, its optional fields as `flags` asks.
    static func gzip(_ content: [UInt8], flags: UInt8 = 0) -> [UInt8] {
        var member: [UInt8] = [0x1F, 0x8B, 8, flags, 0, 0, 0, 0, 0, 3]
        if flags & 0x04 != 0 {
            member += [4, 0] + Array("abcd".utf8)
        }
        if flags & 0x08 != 0 {
            member += Array("user-data".utf8) + [0]
        }
        if flags & 0x10 != 0 {
            member += Array("a comment".utf8) + [0]
        }
        var blocks = stride(from: 0, to: max(content.count, 1), by: 65535).map { start in
            Array(content[start..<min(start + 65535, content.count)])
        }
        if blocks.isEmpty { blocks = [[]] }
        for (index, block) in blocks.enumerated() {
            let length = UInt16(block.count)
            member += [index == blocks.count - 1 ? 1 : 0, UInt8(length & 0xFF), UInt8(length >> 8)]
            member += [UInt8(~length & 0xFF), UInt8(~length >> 8)] + block
        }
        let crc = CRC32.checksum(content)
        let size = UInt32(truncatingIfNeeded: content.count)
        for value in [crc, size] {
            member += (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }
        return member
    }

    static var seeds: [FuzzSeed] {
        let config = Array("#cloud-config\nhostname: dev\nusers:\n  - name: dat\n".utf8)
        let script = Array("#!/bin/sh\necho hello > /tmp/hello\n".utf8)
        let mime = Array(
            """
            Content-Type: multipart/mixed; boundary="b"
            MIME-Version: 1.0

            --b
            Content-Type: text/cloud-config

            #cloud-config
            hostname: dev
            --b--

            """.utf8)
        return [
            FuzzSeed("cloud-config", config),
            FuzzSeed("script", script),
            FuzzSeed("mime", mime),
            FuzzSeed("gzip-cloud-config", gzip(config)),
            FuzzSeed("gzip-script", gzip(script)),
            FuzzSeed("gzip-mime", gzip(mime)),
            FuzzSeed("gzip-header-fields", gzip(config, flags: 0x1C)),
        ]
    }
}

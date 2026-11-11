import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesGuestAgent

// The agent's frames on a DNS connection, in pieces the first byte sizes (ADR-0015, amended): a query that comes out
// is within its bounds under a tag no other waiting query has, at most 128 wait, at most part of a frame waits, and
// each one's answer frees its tag.
enum DNSQueriesFuzz {
    static let target = FuzzTarget(
        name: "dns-queries", maximumSize: 1 << 14, words: [0, 1, 2, 3, 4, 12, 0x1000, 0x1001, 0xFFFF],
        tokens: [frame(1, tag: 1, query(1, "example.com")), [0xC0, 0x0C]],
        seeds: seeds
    ) { bytes in
        guard let size = bytes.first else { return }
        var frames = GuestDNSFrames()
        let rest = Array(bytes.dropFirst())
        let piece = max(1, Int(size))
        for start in stride(from: 0, to: rest.count, by: piece) {
            let queries: [GuestDNSQuery]
            do {
                queries = try frames.read(rest[start..<min(start + piece, rest.count)])
            } catch {
                return
            }
            for query in queries {
                if !(GuestDNSFrames.smallestMessage...GuestDNSFrames.largestQuery).contains(query.message.count) {
                    fatalError("dns-queries: a query past its bounds")
                }
            }
            if frames.waiting.count > GuestDNSFrames.inFlightLimit {
                fatalError("dns-queries: more queries wait than the limit")
            }
            // Every other query is answered at once, as the filter answers the ones it decides locally.
            for query in queries where query.tag % 2 == 0 {
                guard let answer = try? frames.answer(query, with: query.message) else {
                    fatalError("dns-queries: a waiting query has no answer")
                }
                if Array(answer.prefix(GuestDNSFrames.header)) != [3] + tagBytes(query.tag) + length(query.message) {
                    fatalError("dns-queries: an answer's header that is not its query's")
                }
                if frames.waiting.contains(query.tag) {
                    fatalError("dns-queries: an answered tag still waits")
                }
            }
        }
    }

    static func tagBytes(_ tag: UInt32) -> [UInt8] {
        [UInt8(tag >> 24), UInt8(tag >> 16 & 0xFF), UInt8(tag >> 8 & 0xFF), UInt8(tag & 0xFF)]
    }

    static func length(_ body: [UInt8]) -> [UInt8] {
        [UInt8(body.count >> 8 & 0xFF), UInt8(body.count & 0xFF)]
    }

    static func frame(_ kind: UInt8, tag: UInt32, _ body: [UInt8]) -> [UInt8] {
        [kind] + tagBytes(tag) + length(body) + body
    }

    // A query for `name`'s A records with recursion desired, as a stub sends it.
    static func query(_ id: UInt16, _ name: String, type: UInt16 = 1) -> [UInt8] {
        var bytes: [UInt8] = [UInt8(id >> 8), UInt8(id & 0xFF), 0x01, 0, 0, 1, 0, 0, 0, 0, 0, 0]
        for label in name.split(separator: ".") {
            bytes.append(UInt8(label.utf8.count))
            bytes += Array(label.utf8)
        }
        return bytes + [0, UInt8(type >> 8), UInt8(type & 0xFF), 0, 1]
    }

    static let seeds: [FuzzSeed] = [
        FuzzSeed("udp", [255] + frame(1, tag: 1, query(1, "intranet.corp.example"))),
        FuzzSeed(
            "in-parts",
            [3] + frame(1, tag: 1, query(1, "a.example")) + frame(2, tag: 2, query(2, "b.example", type: 28))),
        FuzzSeed(
            "tag-again", [255] + frame(1, tag: 1, query(1, "a.example")) + frame(1, tag: 1, query(2, "a.example"))),
        FuzzSeed("answer-kind", [255] + frame(3, tag: 1, query(1, "a.example"))),
        FuzzSeed("too-long", [255, 1, 0, 0, 0, 1, 0x10, 0x01]),
        FuzzSeed("too-short", [255] + frame(1, tag: 1, [0, 1, 0])),
        FuzzSeed(
            "many", [64] + (1...130).flatMap { frame(1, tag: UInt32($0), query(UInt16($0), "n\($0).example")) }),
    ]
}

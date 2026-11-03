import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

// The agent's list of a workspace's changes, which comes from an untrusted guest (ADR-0082 point 8).
@Suite struct WorkspaceStreamTests {
    static func record(_ fields: [String: Any]) -> Data {
        let json = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        return Data(withUnsafeBytes(of: UInt32(json.count).bigEndian, Array.init)) + json
    }

    static func change(_ path: String, _ change: String = "added", body: String) -> Data {
        let bytes = Data(body.utf8)
        return record([
            "path": path, "change": change, "kind": "file", "executable": false, "size": bytes.count,
            "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
        ]) + bytes
    }

    static let end = record(["end": true, "scanned": 3])

    // The records, in pieces of `piece` bytes as the guest's output may come.
    func read(_ data: Data, piece: Int = 7) throws -> [WorkspaceStream.Record] {
        var stream = WorkspaceStream()
        var records: [WorkspaceStream.Record] = []
        var offset = 0
        while offset < data.count {
            records += try stream.read(data.subdata(in: offset..<min(offset + piece, data.count)))
            offset += piece
        }
        try stream.finish()
        return records
    }

    @Test func readsChangesBodiesLeftOutAndTheEnd() throws {
        let data =
            Self.change("src/a.c", body: "int a;\n")
            + Self.record(["path": "gone.txt", "change": "deleted", "kind": "file", "size": 0])
            + Self.record(["leftOut": "bad\\xff", "reason": "a name that is not UTF-8"])
            + Self.record(["path": "link", "change": "added", "kind": "link", "size": 3, "target": "a.c"])
            + Self.end
        let records = try read(data)
        let changes = records.compactMap { if case .change(let change) = $0 { change } else { nil } }
        #expect(changes.map(\.path) == ["src/a.c", "gone.txt", "link"])
        let body = records.compactMap { if case .body(let piece) = $0 { piece } else { nil } }.reduce(Data(), +)
        #expect(String(decoding: body, as: UTF8.self) == "int a;\n")
        #expect(records.contains(.leftOut(WorkspaceLeftOut(path: "bad\\xff", reason: "a name that is not UTF-8"))))
        #expect(records.last == .end(scanned: 3))
    }

    @Test func refusesWhatNoAgentWouldSend() {
        let refused: [Data] = [
            Data(withUnsafeBytes(of: UInt32((64 << 10) + 1).bigEndian, Array.init)) + Data(count: (64 << 10) + 1),
            Self.change("../escape", body: "x"),
            Self.change("/etc/passwd", body: "x"),
            Self.change("src/.GIT/config", body: "x"),
            Self.change("a\u{0}b", body: "x"),
            Self.record(["path": "a", "change": "added", "kind": "link", "size": 0]),
            Self.record(["neither": true]),
            Self.change("a", body: "x") + Self.end + Data([0]),
        ]
        for data in refused {
            #expect(throws: WorkspaceError.self) { _ = try read(data + Self.end) }
        }
        // A path that is not UTF-8 never decodes as JSON text.
        let json =
            Data(#"{"path":"a"#.utf8) + Data([0xFF]) + Data(#"","change":"deleted","kind":"file","size":0}"#.utf8)
        let invalid = Data(withUnsafeBytes(of: UInt32(json.count).bigEndian, Array.init)) + json
        #expect(throws: WorkspaceError.self) { _ = try read(invalid + Self.end) }
    }

    // The body's digest is checked as it is stored, by the application (WorkspaceSyncTests).
    @Test func refusesAFileWithoutADigestOrACutBody() {
        var stream = WorkspaceStream()
        let header = Self.record([
            "path": "a", "change": "added", "kind": "file", "size": 4, "sha256": String(repeating: "0", count: 63),
        ])
        #expect(throws: WorkspaceError.self) { _ = try stream.read(header + Data("abcd".utf8)) }
        // 66 and 64 bytes of UTF-8.
        for digits in [63, 61] {
            var other = WorkspaceStream()
            let fullwidth = Self.record([
                "path": "a", "change": "added", "kind": "file", "size": 4,
                "sha256": String(repeating: "0", count: digits) + "\u{FF10}",
            ])
            #expect(throws: WorkspaceError.self) { _ = try other.read(fullwidth + Data("abcd".utf8)) }
        }
        #expect(throws: WorkspaceError.self) { _ = try read(Self.change("a", body: "abcd").dropLast(2)) }
        #expect(throws: WorkspaceError.self) { _ = try read(Self.change("a", body: "abcd")) }
    }

    @Test func leavesOutPastItsLimits() throws {
        var data = Data()
        for index in 0...WorkspaceLimits.changes {
            data += Self.record(["path": "f\(index)", "change": "deleted", "kind": "file", "size": 0])
        }
        var stream = WorkspaceStream()
        let records = try stream.read(data + Self.end)
        try stream.finish()
        #expect(records.filter { if case .change = $0 { true } else { false } }.count == WorkspaceLimits.changes)
        #expect(
            records.compactMap { if case .leftOut(let item) = $0 { item.path } else { nil } }
                == ["f\(WorkspaceLimits.changes)"])

        var total = WorkspaceStream(totalBytes: 8, streamBytes: WorkspaceLimits.streamBytes, leftOutBytes: 1 << 20)
        let kept = try total.read(Self.change("a.txt", body: "12345") + Self.change("b.txt", body: "6789"))
        #expect(kept.contains { if case .change(let change) = $0 { change.path == "a.txt" } else { false } })
        guard case .leftOut(let item)? = kept.last else {
            Issue.record("\(kept)")
            return
        }
        #expect(item.path == "b.txt" && item.reason.contains("bytes a diff takes"), "its body is skipped, not kept")
    }

    // The agent leaves out a file over the limit itself, keeps within the stream's, and says it is alive while it
    // hashes.
    @Test func refusesAStreamPastWhatTheAgentSends() throws {
        var large = WorkspaceStream()
        let header = Self.record([
            "path": "big.bin", "change": "added", "kind": "file", "size": WorkspaceLimits.fileBytes + 1,
            "sha256": String(repeating: "a", count: 64),
        ])
        #expect(throws: WorkspaceError.self) { _ = try large.read(header) }

        var leftOut = WorkspaceStream(totalBytes: 8, streamBytes: 1 << 20, leftOutBytes: 100)
        let item = Self.record(["leftOut": String(repeating: "p", count: 40), "reason": "a special file"])
        _ = try leftOut.read(item)
        #expect(throws: WorkspaceError.self) { _ = try leftOut.read(item) }

        var endless = WorkspaceStream(totalBytes: 8, streamBytes: 100, leftOutBytes: 1 << 20)
        let progress = Self.record(["scanned": 10])
        #expect(throws: WorkspaceError.self) {
            for _ in 0...(100 / progress.count) {
                _ = try endless.read(progress)
            }
        }

        #expect(try read(progress + Self.end) == [.end(scanned: 3)])
    }
}

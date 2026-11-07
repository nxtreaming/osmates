import Foundation
import OSMatesApplication
import OSMatesTesting

@testable import OSMatesPlatform

extension GuestFileQuarantine {
    // LaunchServices drops event rows for quarantines written on several threads of one process at once.
    static let oneAtATime: GuestFileQuarantine = {
        let turn = NSLock()
        return GuestFileQuarantine(
            write: { properties, url in try turn.withLock { try system.write(properties, url) } }, read: system.read)
    }()
}

enum GuestCopyFixtures {
    struct TarFailed: Error {}

    // `tar -c -f -` with these arguments, which a guest's tar would send.
    static func tar(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/tar")
        process.arguments = ["-c", "-f", "-"] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw TarFailed() }
        return data
    }

    // mtree(5) lines, so a folder can carry a mode it could not be read with.
    static func tar(spec lines: [String], in root: URL, options: [String] = []) throws -> Data {
        let spec = root.appending(path: "spec-\(UUID().uuidString).mtree")
        try Data((["#mtree"] + lines).joined(separator: "\n").appending("\n").utf8).write(to: spec)
        defer { try? FileManager.default.removeItem(at: spec) }
        return try tar(options + ["-C", root.path(percentEncoded: false), "@" + spec.path(percentEncoded: false)])
    }

    static func send(_ data: Data, to sink: any HostByteSink) async throws {
        var offset = 0
        while offset < data.count {
            let end = min(offset + 65536, data.count)
            try await sink.write(data.subdata(in: offset..<end))
            offset = end
        }
    }

    static func setAttribute(_ name: String, _ value: String, on url: URL) throws {
        let bytes = Array(value.utf8)
        guard setxattr(url.path(percentEncoded: false), name, bytes, bytes.count, 0, XATTR_NOFOLLOW) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func mode(of url: URL) -> mode_t? {
        var status = stat()
        guard lstat(url.path(percentEncoded: false), &status) == 0 else { return nil }
        return status.st_mode & 0o7777
    }

    // Each item below the folder by its path: its kind, mode and bytes or a link's target, as lstat sees them.
    static func snapshot(_ folder: URL) -> [String: String] {
        let root = folder.path(percentEncoded: false)
        var items: [String: String] = [:]
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: root)) ?? [] {
            let full = root + "/" + path
            var status = stat()
            guard lstat(full, &status) == 0 else { continue }
            let content: String
            switch status.st_mode & S_IFMT {
            case S_IFREG: content = (try? Data(contentsOf: URL(filePath: full)).base64EncodedString()) ?? "?"
            case S_IFLNK: content = (try? FileManager.default.destinationOfSymbolicLink(atPath: full)) ?? "?"
            default: content = ""
            }
            items[path] = "\(status.st_mode) \(content) \(QuarantineReading.properties(of: URL(filePath: full)) != nil)"
        }
        return items
    }
}

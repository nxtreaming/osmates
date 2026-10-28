import Foundation

// A diagnostics archive checked by other means than the writer's: unzip(1) unpacks it, file(1) names each entry's type,
// and markers of this file's own look for images in the bytes and in base64 (ADR-0100 point 10).
struct ArchiveScan {
    // Each entry's text by its path under the archive's folder.
    var files: [String: String] = [:]
    var problems: [String] = []

    static let textTypes: Set<String> = ["text/plain", "application/json", "text/x-c", "inode/x-empty"]

    static func scan(_ archive: URL) throws -> ArchiveScan {
        let folder = FileManager.default.temporaryDirectory.appending(path: "archive-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try IntegrationEnvironment.run(URL(filePath: "/usr/bin/unzip"), ["-q", archive.path, "-d", folder.path])
        var scan = ArchiveScan()
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = enumerator?.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let path = url.path.replacingOccurrences(of: folder.path + "/", with: "")
            let relative = path.split(separator: "/").dropFirst().joined(separator: "/")
            let data = try Data(contentsOf: url)
            let type = try IntegrationEnvironment.run(URL(filePath: "/usr/bin/file"), ["--mime-type", "-b", url.path])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !textTypes.contains(type) {
                scan.problems.append("\(relative) is \(type)")
            }
            scan.problems += problems(in: [UInt8](data)).map { "\(relative): \($0)" }
            scan.files[relative] = String(decoding: data, as: UTF8.self)
        }
        return scan
    }

    static let headers: [(String, [UInt8])] = [
        ("PNG", [0x89, 0x50, 0x4E, 0x47]), ("JPEG", [0xFF, 0xD8, 0xFF]), ("GIF", Array("GIF8".utf8)),
        ("WebP", Array("WEBP".utf8)), ("PDF", Array("%PDF".utf8)), ("TIFF", [0x49, 0x49, 0x2A, 0x00]),
        ("TIFF", [0x4D, 0x4D, 0x00, 0x2A]), ("ICNS", Array("icns".utf8)), ("HEIF", Array("ftypheic".utf8)),
        ("AVIF", Array("ftypavif".utf8)), ("QOI", Array("qoif".utf8)), ("PSD", Array("8BPS".utf8)),
    ]

    static func contains(_ bytes: [UInt8], _ needle: [UInt8]) -> Bool {
        guard bytes.count >= needle.count else { return false }
        return (0...(bytes.count - needle.count)).contains { bytes[$0..<($0 + needle.count)].elementsEqual(needle) }
    }

    static func problems(in bytes: [UInt8]) -> [String] {
        var found: [String] = []
        if let control = bytes.first(where: { $0 < 0x20 && ![0x09, 0x0A, 0x0D].contains($0) }) {
            found.append("control byte \(control)")
        }
        for (format, header) in headers where contains(bytes, header) {
            found.append("the bytes of \(format)")
        }
        let text = String(decoding: bytes, as: UTF8.self)
        for marker in ["data:image/", "<svg"] where text.lowercased().contains(marker) {
            found.append("\(marker)")
        }
        let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/-_")
        for run in text.split(whereSeparator: { !alphabet.contains($0) }) where run.count >= 64 {
            let standard = run.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            for offset in 0..<4 {
                let usable = (standard.count - offset) / 4 * 4
                let slice = standard.dropFirst(offset).prefix(usable)
                guard let decoded = Data(base64Encoded: String(slice)) else { continue }
                for (format, header) in headers where contains([UInt8](decoded), header) {
                    found.append("\(format) in base64")
                }
            }
        }
        return found
    }
}

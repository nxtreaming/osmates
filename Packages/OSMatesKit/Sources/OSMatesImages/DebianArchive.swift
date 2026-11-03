import Foundation
import OSMatesDomain

// The parts of a Debian archive that lead from a signed InRelease file to one package's files.
enum DebianArchive {
    struct Package: Equatable {
        var version: String
        var filename: String
        var digest: FileDigest
    }

    // The SHA-256 an InRelease file lists for `path`, such as main/binary-all/Packages.xz.
    static func digest(of path: String, inRelease text: String) -> FileDigest? {
        var inSection = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if !line.hasPrefix(" ") {
                inSection = line == "SHA256:"
                continue
            }
            let fields = line.split(separator: " ")
            if inSection, fields.count == 3, fields[2] == path {
                return FileDigest(algorithm: .sha256, hex: String(fields[0]).lowercased())
            }
        }
        return nil
    }

    // The stanza of `name` in a Packages file.
    static func package(named name: String, in text: String) -> Package? {
        for stanza in text.components(separatedBy: "\n\n") {
            var fields: [String: String] = [:]
            for line in stanza.split(separator: "\n") where !line.hasPrefix(" ") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                fields[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard fields["Package"] == name, let version = fields["Version"], let filename = fields["Filename"],
                let hex = fields["SHA256"]
            else { continue }
            return Package(version: version, filename: filename, digest: FileDigest(algorithm: .sha256, hex: hex))
        }
        return nil
    }

    // The byte range of `name` in an ar archive, the container of a .deb file.
    static func member(named name: String, in archive: FileHandle) throws -> (offset: UInt64, size: UInt64) {
        guard try archive.read(upToCount: 8) == Data("!<arch>\n".utf8) else {
            throw ImageError.invalidArchive("not an ar archive")
        }
        var offset: UInt64 = 8
        while let header = try archive.read(upToCount: 60), header.count == 60 {
            let digits = String(decoding: header[48..<58], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            guard header.suffix(2) == Data("`\n".utf8), digits.isASCIIDigits(), let size = UInt64(digits) else {
                throw ImageError.invalidArchive("a malformed ar member header")
            }
            let memberName = String(decoding: header[0..<16], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            offset += 60
            if memberName == name || memberName == name + "/" {
                return (offset, size)
            }
            // Members start at even offsets.
            offset += size + size % 2
            try archive.seek(toOffset: offset)
        }
        throw ImageError.memberMissing(name)
    }
}

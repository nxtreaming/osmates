// Downloads Alpine Linux packages and verifies them the way `apk` does, for scripts/test/make-test-guest.sh.
//
// The chain of trust starts at the signing keys in the Alpine minirootfs, which the caller has verified against
// the release checksum:
//   1. Each repository's APKINDEX.tar.gz is signed with one of those keys (RSA, checked with openssl).
//   2. The index records, for each package, the SHA-1 of the package's control section ("C:Q1...").
//   3. The control section records the SHA-256 of the package's data section ("datahash").
// An Alpine package, and the index, are gzip streams concatenated: signature, control, then data.
//
// Usage: fetch-alpine-packages.swift --keys <dir> --output <dir> --repository <url> [--repository <url>]...
//        <package>...
// Prints the path of each verified package.

import CryptoKit
import Foundation
import zlib

struct Failure: Error, CustomStringConvertible {
    var description: String
}

// MARK: - Arguments

var keysDirectory: URL?
var outputDirectory: URL?
var repositories: [URL] = []
var packageNames: [String] = []
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--keys": keysDirectory = arguments.popFirst().map { URL(filePath: $0) }
    case "--output": outputDirectory = arguments.popFirst().map { URL(filePath: $0) }
    case "--repository": if let url = arguments.popFirst().flatMap(URL.init(string:)) { repositories.append(url) }
    default: packageNames.append(argument)
    }
}
guard let keysDirectory, let outputDirectory, !repositories.isEmpty, !packageNames.isEmpty else {
    FileHandle.standardError.write(
        Data("usage: fetch-alpine-packages.swift --keys <dir> --output <dir> --repository <url>... <package>...\n".utf8))
    exit(64)
}

// MARK: - Gzip members and tar entries

func gzipMembers(of data: Data) throws -> [(raw: Data, contents: Data)] {
    let bytes = [UInt8](data)
    var members: [(Data, Data)] = []
    var offset = 0
    while offset < bytes.count {
        let (contents, length) = try inflateMember(bytes, from: offset)
        members.append((Data(bytes[offset..<offset + length]), contents))
        offset += length
    }
    return members
}

// Returns the contents and the compressed length of the gzip stream at `start`.
func inflateMember(_ bytes: [UInt8], from start: Int) throws -> (Data, Int) {
    var stream = z_stream()
    // 15 + 16: the largest window, with a gzip header and trailer.
    guard inflateInit2_(&stream, 15 + 16, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
        throw Failure(description: "cannot initialise zlib")
    }
    defer { inflateEnd(&stream) }
    var contents = Data()
    var output = [UInt8](repeating: 0, count: 1 << 16)
    return try bytes.withUnsafeBufferPointer { input in
        guard let base = input.baseAddress else { throw Failure(description: "empty gzip stream") }
        stream.next_in = UnsafeMutablePointer(mutating: base + start)
        stream.avail_in = uInt(bytes.count - start)
        while true {
            let status = output.withUnsafeMutableBufferPointer { buffer in
                stream.next_out = buffer.baseAddress
                stream.avail_out = uInt(buffer.count)
                let status = inflate(&stream, Z_NO_FLUSH)
                contents.append(contentsOf: buffer.prefix(buffer.count - Int(stream.avail_out)))
                return status
            }
            if status == Z_STREAM_END {
                return (contents, bytes.count - start - Int(stream.avail_in))
            }
            guard status == Z_OK else { throw Failure(description: "corrupt gzip stream at byte \(start)") }
        }
    }
}

func tarFiles(_ archive: Data) throws -> [String: Data] {
    let bytes = [UInt8](archive)
    var files: [String: Data] = [:]
    var offset = 0
    while offset + 512 <= bytes.count, bytes[offset] != 0 {
        let header = bytes[offset..<offset + 512]
        let name = String(decoding: header.prefix(100).prefix { $0 != 0 }, as: UTF8.self)
        let sizeField = header.dropFirst(124).prefix(12).prefix { $0 != 0 && $0 != 0x20 }
        // Int(_:radix:) also takes a sign; the archive comes from the mirror before its signature is checked.
        guard sizeField.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "7")).contains($0) }),
            let size = sizeField.isEmpty ? 0 : Int(String(decoding: sizeField, as: UTF8.self), radix: 8),
            size <= bytes.count - offset - 512
        else { throw Failure(description: "bad size field in the tar entry at byte \(offset)") }
        let type = header[offset + 156]
        if type == UInt8(ascii: "0") || type == 0 {
            files[name] = Data(bytes[offset + 512..<offset + 512 + size])
        }
        offset += 512 + (size + 511) / 512 * 512
    }
    return files
}

// MARK: - Verification

func verifySignature(_ signatures: [String: Data], over signed: Data, what: String) throws {
    guard let (name, signature) = signatures.first(where: { $0.key.hasPrefix(".SIGN.RSA") }) else {
        throw Failure(description: "\(what) is not signed")
    }
    let isSHA256 = name.hasPrefix(".SIGN.RSA256.")
    let keyName = String(name.dropFirst(isSHA256 ? ".SIGN.RSA256.".count : ".SIGN.RSA.".count))
    let key = keysDirectory.appending(path: keyName)
    guard FileManager.default.fileExists(atPath: key.path) else {
        throw Failure(description: "\(what) is signed with an unknown key: \(keyName)")
    }
    let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    try signature.write(to: scratch.appending(path: "signature"))
    try signed.write(to: scratch.appending(path: "signed"))
    let openssl = Process()
    openssl.executableURL = URL(filePath: "/usr/bin/openssl")
    openssl.arguments = [
        "dgst", isSHA256 ? "-sha256" : "-sha1", "-verify", key.path,
        "-signature", scratch.appending(path: "signature").path, scratch.appending(path: "signed").path,
    ]
    openssl.standardOutput = FileHandle.nullDevice
    openssl.standardError = FileHandle.nullDevice
    try openssl.run()
    openssl.waitUntilExit()
    guard openssl.terminationStatus == 0 else { throw Failure(description: "\(what) has a bad signature") }
}

func download(_ url: URL) async throws -> Data {
    let (data, response) = try await URLSession.shared.data(from: url)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
        throw Failure(description: "cannot download \(url)")
    }
    return data
}

struct IndexEntry {
    var repository: URL
    var version: String
    var controlChecksum: String
}

// MARK: - Main

do {
    var index: [String: IndexEntry] = [:]
    for repository in repositories {
        let members = try gzipMembers(of: try await download(repository.appending(path: "APKINDEX.tar.gz")))
        guard members.count == 2 else { throw Failure(description: "unexpected APKINDEX layout in \(repository)") }
        try verifySignature(tarFiles(members[0].contents), over: members[1].raw, what: "\(repository) APKINDEX")
        guard let indexFile = try tarFiles(members[1].contents)["APKINDEX"] else {
            throw Failure(description: "\(repository) has no APKINDEX")
        }
        let text = String(decoding: indexFile, as: UTF8.self)
        for record in text.components(separatedBy: "\n\n") {
            var fields: [Character: String] = [:]
            for line in record.split(separator: "\n") where line.dropFirst().first == ":" {
                if let key = line.first { fields[key] = String(line.dropFirst(2)) }
            }
            if let name = fields["P"], let version = fields["V"], let checksum = fields["C"], index[name] == nil {
                index[name] = IndexEntry(repository: repository, version: version, controlChecksum: checksum)
            }
        }
    }

    try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    for name in packageNames {
        guard let entry = index[name] else { throw Failure(description: "no package \(name)") }
        let file = "\(name)-\(entry.version).apk"
        let destination = outputDirectory.appending(path: file)
        // A package downloaded earlier is verified again rather than downloaded again.
        var package = (try? Data(contentsOf: destination)) ?? Data()
        if package.isEmpty {
            package = try await download(entry.repository.appending(path: file))
        }
        let members = try gzipMembers(of: package)
        guard members.count == 3 else { throw Failure(description: "unexpected layout of \(file)") }

        let controlChecksum = "Q1" + Data(Insecure.SHA1.hash(data: members[1].raw)).base64EncodedString()
        guard controlChecksum == entry.controlChecksum else {
            throw Failure(description: "\(file) does not match the signed index")
        }
        let info = try tarFiles(members[1].contents)[".PKGINFO"].map { String(decoding: $0, as: UTF8.self) } ?? ""
        let dataHash = info.split(separator: "\n").first { $0.hasPrefix("datahash = ") }?.dropFirst("datahash = ".count)
        let actualHash = SHA256.hash(data: members[2].raw).map { String(format: "%02x", $0) }.joined()
        guard let dataHash, dataHash == actualHash else {
            throw Failure(description: "the contents of \(file) do not match its control section")
        }

        try package.write(to: destination)
        print(destination.path)
    }
} catch {
    FileHandle.standardError.write(Data("fetch-alpine-packages: \(error)\n".utf8))
    exit(1)
}

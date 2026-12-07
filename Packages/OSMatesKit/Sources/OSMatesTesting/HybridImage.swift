import CryptoKit
import Foundation

// Made once per set of files and format in a test process; tests only read the image.
public enum HybridImage {
    public static func make(_ files: [String: Data], format: [String] = ["-udf", "-udf-version", "1.50"])
        async throws -> URL
    {
        try await made.image(files, format: format)
    }

    private static let made = Made()

    private actor Made {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-hybrid-images-\(getpid())", directoryHint: .isDirectory)
        var images: [String: Task<URL, any Error>] = [:]

        func image(_ files: [String: Data], format: [String]) async throws -> URL {
            var hash = SHA256()
            for (path, data) in files.sorted(by: { $0.key < $1.key }) {
                hash.update(data: Data("\(path)\u{0}\(data.count)\u{0}".utf8) + data)
            }
            hash.update(data: Data(format.joined(separator: "\u{0}").utf8))
            let key = hash.finalize().map { String(format: "%02x", $0) }.joined()
            if let made = images[key] {
                return try await made.value
            }
            let made = Task { [folder] in try await Self.make(files, format: format, as: key, in: folder) }
            images[key] = made
            return try await made.value
        }

        static func make(_ files: [String: Data], format: [String], as key: String, in folder: URL) async throws
            -> URL
        {
            let contents = folder.appending(path: key, directoryHint: .isDirectory)
            for (path, data) in files {
                let file = contents.appending(path: path)
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file)
            }
            let image = folder.appending(path: "\(key).iso")
            let made = try await HostTool.run(
                "/usr/bin/hdiutil", ["makehybrid", "-quiet", "-o", image.path] + format + [contents.path])
            guard made.status == 0 else {
                throw Failed(status: made.status, output: String(decoding: made.output + made.errors, as: UTF8.self))
            }
            return image
        }
    }

    public struct Failed: Error, CustomStringConvertible {
        public let status: Int32
        public let output: String

        public var description: String { "hdiutil makehybrid exited with \(status): \(output)" }
    }
}

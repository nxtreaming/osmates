import Foundation
import OSMatesDomain

// The bytes are the guest's: no link, a cap before a read, the index's SHA-256 after (ADR-0107 point 12).
public struct RecordingFileReader: Sendable {
    public static let treeLimit: UInt64 = 16 << 20
    static let chunk = 1 << 20

    private let files: any HostFileSystem
    private let castLimit: UInt64
    private let castShown: Int

    // The writer's cut marker, its end's events and a crash's closing marker can follow its cap.
    public static let castTrailer: UInt64 = 4 << 10

    // A cast is hashed whole up to the writer's cap; the app shows its first `castShown` bytes.
    public init(files: any HostFileSystem, castLimit: UInt64 = RecordingLimits().cast, castShown: Int = 8 << 20) {
        self.files = files
        self.castLimit = castLimit + Self.castTrailer
        self.castShown = castShown
    }

    // A screen of the index's size in pixels, four bytes each, and room for PNG's own bytes; nil for sides no screen
    // has.
    public static func screenLimit(width: Int, height: Int) -> UInt64? {
        guard width > 0, height > 0 else { return nil }
        let (pixels, wide) = UInt64(width).multipliedReportingOverflow(by: UInt64(height))
        let (bytes, large) = pixels.multipliedReportingOverflow(by: 4)
        let (limit, over) = bytes.addingReportingOverflow(1 << 20)
        return wide || large || over ? nil : limit
    }

    public func screen(_ line: RecordingIndexLine, in folder: URL) throws -> Data {
        guard let file = line.file else { throw RecordingFileProblem.notInIndex(nil) }
        guard let width = line.width, let height = line.height,
            let limit = Self.screenLimit(width: width, height: height)
        else { throw RecordingFileProblem.notInIndex(file) }
        return try checked(try read(file, in: folder, limit: limit), file, sha256: line.sha256)
    }

    public func tree(_ line: RecordingIndexLine, in folder: URL) throws -> Data {
        guard let file = line.file else { throw RecordingFileProblem.notInIndex(nil) }
        return try checked(try read(file, in: folder, limit: Self.treeLimit), file, sha256: line.sha256)
    }

    // Hashed whole up to the writer's cap, and its start; `sha256` is the cast's end's, nil while its program runs.
    public func cast(_ file: String, sha256: String?, in folder: URL) async throws -> (data: Data, isCut: Bool) {
        let path = try plain(file, in: folder, limit: castLimit)
        let source = try files.openFile(path)
        var shown = Data()
        var isCut = false
        var total: UInt64 = 0
        do {
            while let data = try await source.read(upTo: Self.chunk) {
                total += UInt64(data.count)
                guard total <= castLimit else { throw RecordingFileProblem.tooLarge(file, limit: castLimit) }
                let room = castShown - shown.count
                if data.count > room {
                    isCut = true
                }
                shown.append(data.prefix(room))
            }
        } catch {
            await source.cancel()
            throw error
        }
        let digest = try await source.finish()
        if let sha256, digest != sha256 {
            throw RecordingFileProblem.differs(file)
        }
        return (shown, isCut)
    }

    // A video's path once its whole file has the SHA-256 its end gives, up to the recording's video budget.
    public func video(_ file: String, sha256: String, in folder: URL, limit: UInt64 = RecordingLimits().video)
        async throws -> String
    {
        let path = try plain(file, in: folder, limit: limit)
        let source = try files.openFile(path)
        do {
            while try await source.read(upTo: Self.chunk) != nil {}
        } catch {
            await source.cancel()
            throw error
        }
        guard try await source.finish() == sha256 else { throw RecordingFileProblem.differs(file) }
        return path
    }

    private func read(_ file: String, in folder: URL, limit: UInt64) throws -> Data {
        Data(try files.read(try plain(file, in: folder, limit: limit), limit: limit))
    }

    private func plain(_ file: String, in folder: URL, limit: UInt64) throws -> String {
        var base = folder.path(percentEncoded: false)
        while base.count > 1, base.hasSuffix("/") {
            base.removeLast()
        }
        let path = folder.appending(path: file).path(percentEncoded: false)
        guard !file.split(separator: "/").contains(".."), let plain = files.plainPath(path, inside: base),
            let status = files.status(of: plain), status.kind == .file
        else { throw RecordingFileProblem.notPlain(file) }
        guard status.size <= limit else { throw RecordingFileProblem.tooLarge(file, limit: limit) }
        return plain
    }

    private func checked(_ data: Data, _ file: String, sha256: String?) throws -> Data {
        guard let sha256, AuditDigest.sha256Hex(data) == sha256 else { throw RecordingFileProblem.differs(file) }
        return data
    }
}

public enum RecordingFileProblem: Error, Hashable, Sendable {
    // A link, or not a file in the recording's folder.
    case notPlain(String)
    // The index has no line for the file, or one without what reading it takes; nil for a line that names no file.
    case notInIndex(String?)
    case tooLarge(String, limit: UInt64)
    // Its SHA-256 is not the one the index gives.
    case differs(String)
}

extension RecordingFileProblem: HostTextConvertible {
    public var text: HostText {
        switch self {
        case .notPlain(let file):
            "\(guest: file) is not a file of the recording's folder, so it was not read."
        case .notInIndex(let file?):
            "The recording's index does not describe \(guest: file), so it was not read."
        case .notInIndex(nil):
            "A line of the recording's index names no file, so nothing was read."
        case .tooLarge(let file, let limit):
            "\(guest: file) holds more than \(limit) bytes, more than the recording wrote, so it was not read."
        case .differs(let file):
            "\(guest: file) is not what the recording wrote: its SHA-256 differs from the index's."
        }
    }
}

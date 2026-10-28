import Foundation
import OSMatesDomain

// Each file's SHA-256 is taken while it is copied and compared with the index's (ADR-0101 point 16).
public struct RecordingExportWriter: Sendable {
    static let chunk = 1 << 20

    private let files: any HostFileSystem

    public init(files: any HostFileSystem) {
        self.files = files
    }

    // What it could not copy, or copied with another SHA-256 than the index's; the rest is written.
    public func write(_ export: RecordingExport, to folder: String) async throws -> [String] {
        let target = try files.resolve(folder).path
        guard try files.contents(of: target).isEmpty else {
            throw ServiceError.invalidInput("\(folder) is not empty; export into a new or empty folder.")
        }
        let document = try files.createFile(target + "/trajectory.json")
        do {
            try await document.write(try export.document.json)
            _ = try await document.finish()
        } catch {
            await document.cancel()
            throw error
        }
        // Links above the recording's folder are the Mac's own; none is followed inside it.
        let recording = try files.resolve(export.folder.path(percentEncoded: false)).path
        var problems: [String] = []
        for file in export.files {
            let source: any HostByteSource
            do {
                source = try files.openFile(recording + "/" + file.file)
            } catch {
                problems.append("\(file.name) is missing from the recording: \(error)")
                continue
            }
            do {
                let digest = try await copy(source, to: target + "/" + file.name)
                if let expected = file.sha256, digest != expected {
                    problems.append(
                        "\(file.name) differs from the recording's index: its SHA-256 is \(digest), not \(expected).")
                }
            } catch {
                problems.append("\(file.name) could not be written: \(error)")
            }
        }
        return problems
    }

    private func copy(_ source: any HostByteSource, to path: String) async throws -> String {
        let sink: any HostByteSink
        do {
            sink = try files.createFile(path)
        } catch {
            await source.cancel()
            throw error
        }
        do {
            while let data = try await source.read(upTo: Self.chunk) {
                try await sink.write(data)
            }
            let digest = try await source.finish()
            _ = try await sink.finish()
            return digest
        } catch {
            await source.cancel()
            await sink.cancel()
            throw error
        }
    }
}

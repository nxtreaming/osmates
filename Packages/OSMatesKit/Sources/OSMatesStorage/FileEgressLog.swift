import Foundation
import OSMatesApplication
import OSMatesDomain

// Each machine's egress log as JSON Lines: whole lines appended with O_APPEND, the file renamed to `<id>.1.jsonl` and
// on at 8 MiB with four kept, and a tail read across them without a partial last line (ADR-0086 decision 16).
public struct FileEgressLog: EgressLog {
    public let fileLimit: Int
    public let filesKept: Int

    public init(fileLimit: Int = EgressLogs.fileLimit, filesKept: Int = EgressLogs.filesKept) {
        self.fileLimit = fileLimit
        self.filesKept = filesKept
    }

    public func append(_ records: [EgressRecord], to file: URL) throws {
        guard !records.isEmpty else { return }
        var data = Data()
        for record in records {
            data.append(try record.line())
        }
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int,
            size > 0, size + data.count > fileLimit
        {
            try rotate(file)
        }
        let descriptor = open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(descriptor) }
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let written = write(descriptor, base + offset, bytes.count - offset)
                guard written > 0 else { throw CocoaError(.fileWriteUnknown) }
                offset += written
            }
        }
    }

    public func tail(of file: URL, limit: Int) throws -> [EgressRecord] {
        var records: [EgressRecord] = []
        for part in parts(of: file).reversed() {
            guard let data = FileManager.default.contents(atPath: part.path) else { continue }
            var lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
            // A line a writer has yet to end is not read.
            if data.last != 0x0A, !lines.isEmpty { lines.removeLast() }
            records = lines.compactMap { try? EgressRecord.decode(line: $0) } + records
            if records.count >= limit { break }
        }
        return Array(records.suffix(limit))
    }

    public func purge(in folder: URL, writtenBefore cutoff: Date, keeping: Set<VirtualMachineID>) throws -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var machines: [String: [URL]] = [:]
        for name in names where name.hasSuffix(".jsonl") {
            let id = String(name.prefix { $0 != "." })
            machines[id, default: []].append(folder.appending(path: name))
        }
        var removed: [URL] = []
        for (id, files) in machines {
            if let machine = VirtualMachineID(id), keeping.contains(machine) { continue }
            let written = files.compactMap { file in
                (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date
            }.max()
            guard let written, written < cutoff else { continue }
            for file in files {
                try FileManager.default.removeItem(at: file)
                removed.append(file)
            }
        }
        return removed
    }

    // The current file last, the oldest rotation first.
    private func parts(of file: URL) -> [URL] {
        let rotations = (1..<filesKept).reversed().map { rotation(of: file, $0) }
        return (rotations + [file]).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func rotation(of file: URL, _ number: Int) -> URL {
        let base = file.deletingPathExtension().lastPathComponent
        return file.deletingLastPathComponent().appending(path: "\(base).\(number).jsonl")
    }

    private func rotate(_ file: URL) throws {
        let manager = FileManager.default
        let oldest = rotation(of: file, filesKept - 1)
        if manager.fileExists(atPath: oldest.path) { try manager.removeItem(at: oldest) }
        for number in (1..<(filesKept - 1)).reversed() {
            let from = rotation(of: file, number)
            if manager.fileExists(atPath: from.path) {
                try manager.moveItem(at: from, to: rotation(of: file, number + 1))
            }
        }
        try manager.moveItem(at: file, to: rotation(of: file, 1))
    }
}

import Foundation
import OSMatesApplication
import OSMatesDomain

// Each machine's egress log as JSON Lines: whole lines appended with O_APPEND, the file renamed to `<id>.1.jsonl` and
// on at 8 MiB with four kept, and a tail read across them without a partial last line (ADR-0086 decision 16). A reader
// that goes on where it stopped follows its file by device and inode through the renames, as log shippers do.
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

    // The newest file's end: between a rotation's rename and the next write, that is the first rotation.
    public func end(of file: URL) -> EgressLogPosition {
        for url in parts(of: file).reversed() {
            guard let part = Part(url) else { continue }
            defer { part.close() }
            return EgressLogPosition(file: part.identity, offset: part.lastLineEnd())
        }
        return .noFile
    }

    public func read(_ file: URL, after position: EgressLogPosition, maxBytes: Int) throws -> EgressLogRead {
        let parts = opened(file)
        defer {
            for part in parts {
                part.close()
            }
        }
        guard !parts.isEmpty else {
            return EgressLogRead(lines: [], next: position.file == nil ? position : .noFile)
        }
        var first = 0
        var offset: UInt64 = 0
        var lost = false
        if let identity = position.file {
            if let index = parts.firstIndex(where: { $0.identity == identity }), parts[index].size >= position.offset {
                first = index
                offset = position.offset
            } else {
                lost = true
            }
        }
        var lines: [Data] = []
        var remaining = max(maxBytes, 0)
        var next = EgressLogPosition(file: parts[first].identity, offset: offset)
        for index in first..<parts.count {
            let part = parts[index]
            let start = index == first ? offset : 0
            let isCurrent = index == parts.count - 1
            // What the file held as it was opened: lines written since wait for the next read.
            let wanted = min(remaining, part.size > start ? Int(clamping: part.size - start) : 0)
            let data = try part.read(from: start, count: wanted)
            let atEnd = wanted < remaining || data.count < wanted
            var taken = data.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
            // A rotated file is never written again: a last line without its line feed is its last.
            if atEnd, !isCurrent {
                taken = data.count
            }
            lines += data.prefix(taken).split(separator: 0x0A).map { Data($0) }
            remaining -= taken
            next = EgressLogPosition(file: part.identity, offset: start + UInt64(taken))
            guard atEnd else {
                return EgressLogRead(lines: lines, next: next, lost: lost, more: true)
            }
        }
        return EgressLogRead(lines: lines, next: next, lost: lost)
    }

    // The log's files, oldest first and each once: opened from the current back, so a rotation meanwhile shows as a
    // file seen twice, not as one missed.
    private func opened(_ file: URL) -> [Part] {
        var opened: [Part] = []
        for url in parts(of: file).reversed() {
            guard let part = Part(url) else { continue }
            if opened.contains(where: { $0.identity == part.identity }) {
                part.close()
                continue
            }
            opened.append(part)
        }
        return opened.reversed()
    }

    // A plain file of the log, opened without following a link or waiting on a pipe.
    private struct Part {
        let descriptor: Int32
        let identity: EgressLogPosition.File
        let size: UInt64

        init?(_ url: URL) {
            let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            var status = stat()
            guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
                Darwin.close(descriptor)
                return nil
            }
            self.descriptor = descriptor
            identity = EgressLogPosition.File(device: UInt64(UInt32(bitPattern: status.st_dev)), inode: status.st_ino)
            size = UInt64(max(status.st_size, 0))
        }

        func close() {
            Darwin.close(descriptor)
        }

        // Up to `count` bytes from `offset`, fewer at the file's end.
        func read(from offset: UInt64, count: Int) throws -> Data {
            var data = Data(count: count)
            var filled = 0
            while filled < count {
                let read = data.withUnsafeMutableBytes { buffer -> Int in
                    guard let base = buffer.baseAddress else { return 0 }
                    return pread(descriptor, base + filled, count - filled, off_t(offset) + off_t(filled))
                }
                guard read >= 0 else { throw CocoaError(.fileReadUnknown) }
                guard read > 0 else { break }
                filled += read
            }
            return Data(data.prefix(filled))
        }

        // After the last line feed, so a line the writer has yet to end is read whole later.
        func lastLineEnd() -> UInt64 {
            var end = size
            let chunk: UInt64 = 4096
            while end > 0 {
                let start = end > chunk ? end - chunk : 0
                guard let data = try? read(from: start, count: Int(end - start)), data.count == Int(end - start) else {
                    return size
                }
                if let newline = data.lastIndex(of: 0x0A) {
                    return start + UInt64(newline) + 1
                }
                end = start
            }
            return 0
        }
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

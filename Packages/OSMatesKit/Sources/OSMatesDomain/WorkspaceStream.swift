import Foundation

// `osmates-agent workspace changes` as it arrives (ADR-0082 point 8). The guest is untrusted: anything but its records,
// within the limits the agent keeps, is a broken protocol.
public struct WorkspaceStream: Sendable {
    public enum Record: Equatable, Sendable {
        // A changed file's bytes follow as `body` pieces, then `bodyEnd`.
        case change(WorkspaceChange)
        case body(Data)
        case bodyEnd
        case leftOut(WorkspaceLeftOut)
        case end(scanned: Int)
    }

    private enum Expecting {
        case length
        case header(Int)
        // Bytes of a body still to come, and whether they go to the reader.
        case body(remaining: UInt64, kept: Bool)
        case nothing
    }

    private var buffer = Data()
    private var expecting = Expecting.length
    private var changes = 0
    private var bytes: UInt64 = 0
    private var received: UInt64 = 0
    private var leftOutBytes = 0
    public private(set) var isEnded = false
    private let limits: (total: UInt64, stream: UInt64, leftOut: Int)

    public init() {
        self.init(
            totalBytes: WorkspaceLimits.totalBytes, streamBytes: WorkspaceLimits.streamBytes,
            leftOutBytes: WorkspaceLimits.leftOutBytes)
    }

    init(totalBytes: UInt64, streamBytes: UInt64, leftOutBytes: Int) {
        limits = (totalBytes, streamBytes, leftOutBytes)
    }

    public mutating func read(_ data: Data) throws -> [Record] {
        received += UInt64(data.count)
        guard received <= limits.stream else {
            throw broken("it is over the \(limits.stream) bytes a list may have")
        }
        // What is left of the last read, and this one; records are taken by offset and the rest kept once at the end.
        let pending = buffer + data
        var offset = pending.startIndex
        defer { buffer = Data(pending[offset...]) }
        var records: [Record] = []
        while true {
            let available = pending.endIndex - offset
            switch expecting {
            case .nothing:
                guard available == 0 else { throw broken("bytes came after the end record") }
                return records
            case .length:
                guard available >= 4 else { return records }
                let length = pending[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
                offset += 4
                guard (1...WorkspaceLimits.header).contains(length) else {
                    throw broken("a record of \(length) bytes is outside 1 to \(WorkspaceLimits.header)")
                }
                expecting = .header(length)
            case .header(let length):
                guard available >= length else { return records }
                let header = Data(pending[offset..<offset + length])
                offset += length
                records += try take(header)
            case .body(let remaining, let kept):
                guard remaining > 0 else {
                    expecting = .length
                    if kept { records.append(.bodyEnd) }
                    continue
                }
                guard available > 0 else { return records }
                let count = Int(min(remaining, UInt64(available)))
                if kept {
                    records.append(.body(Data(pending[offset..<offset + count])))
                }
                offset += count
                expecting = .body(remaining: remaining - UInt64(count), kept: kept)
            }
        }
    }

    // At the end of the agent's output.
    public func finish() throws {
        guard isEnded, buffer.isEmpty else { throw broken("the list ended before its end record") }
    }

    private struct Header: Decodable {
        var path: String?
        var change: WorkspaceChange.Change?
        var kind: WorkspaceEntry.Kind?
        var executable: Bool?
        var size: UInt64?
        var sha256: String?
        var target: String?
        var leftOut: String?
        var reason: String?
        var end: Bool?
        var scanned: Int?
    }

    private mutating func take(_ data: Data) throws -> [Record] {
        let header: Header
        do {
            header = try JSONDecoder().decode(Header.self, from: data)
        } catch {
            throw broken("a record is not the JSON of one")
        }
        if header.end == true {
            guard let scanned = header.scanned, scanned >= 0 else { throw broken("the end record counts nothing") }
            isEnded = true
            expecting = .nothing
            return [.end(scanned: scanned)]
        }
        if let path = header.leftOut {
            guard !path.isEmpty, path.utf8.count <= 4 * WorkspaceLimits.pathBytes, !path.contains("\0") else {
                throw broken("a left-out record names no path")
            }
            expecting = .length
            return try [leftOut(WorkspaceLeftOut(path: path, reason: GuestText.printable(header.reason ?? "")))]
        }
        if header.path == nil, header.scanned != nil {
            expecting = .length
            return []
        }
        guard let path = header.path, let change = header.change, let kind = header.kind else {
            throw broken("a record is neither a change, a left-out item nor the end")
        }
        try WorkspacePath.validate(path)
        let record = WorkspaceChange(
            path: path, change: change, kind: kind, executable: header.executable ?? false, size: header.size ?? 0,
            sha256: header.sha256 ?? "", target: header.target)
        if kind == .link, change != .deleted {
            guard let target = record.target, !target.isEmpty, !target.contains("\0"),
                target.utf8.count <= WorkspaceLimits.pathBytes
            else { throw broken("link \(GuestText.quoted(path)) has no target") }
        }
        guard record.hasBody else {
            expecting = .length
            return try counted(record)
        }
        guard record.sha256.count == 64, record.sha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
            throw broken("file \(GuestText.quoted(path)) has no SHA-256")
        }
        // The agent leaves such a file out itself.
        guard record.size <= WorkspaceLimits.fileBytes else {
            throw broken("file \(GuestText.quoted(path)) has \(record.size) bytes, over \(WorkspaceLimits.fileBytes)")
        }
        let reason: String? =
            if changes >= WorkspaceLimits.changes {
                "past the \(WorkspaceLimits.changes) changes a diff takes"
            } else if bytes + record.size > limits.total {
                "past the \(limits.total) bytes a diff takes"
            } else {
                nil
            }
        expecting = .body(remaining: record.size, kept: reason == nil)
        if let reason {
            return try [leftOut(WorkspaceLeftOut(path: path, reason: reason))]
        }
        bytes += record.size
        return try counted(record)
    }

    private mutating func counted(_ change: WorkspaceChange) throws -> [Record] {
        guard changes < WorkspaceLimits.changes else {
            return try [
                leftOut(
                    WorkspaceLeftOut(
                        path: change.path, reason: "past the \(WorkspaceLimits.changes) changes a diff takes"))
            ]
        }
        changes += 1
        return [.change(change)]
    }

    private mutating func leftOut(_ item: WorkspaceLeftOut) throws -> Record {
        leftOutBytes += item.path.utf8.count + item.reason.utf8.count
        guard leftOutBytes <= limits.leftOut else {
            throw broken("what it left out is over \(limits.leftOut) bytes")
        }
        return .leftOut(item)
    }

    private func broken(_ reason: String) -> WorkspaceError {
        .brokenStream(reason)
    }
}

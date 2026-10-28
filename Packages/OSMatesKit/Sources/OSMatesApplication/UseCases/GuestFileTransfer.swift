import Foundation
import OSMatesDomain

// No message carries more than one chunk (ADR-0016), so a file moves as chunks, several at a time.
extension VirtualMachineService {
    // Hands the file from `start` to `receive` in order, at most `limit` bytes, and returns whether it reached the end.
    public func readFile(
        _ path: String,
        in id: VirtualMachineID,
        from start: UInt64 = 0,
        limit: UInt64 = .max,
        receive: (Data) async throws -> Void
    ) async throws -> Bool {
        let chunk = UInt64(GuestFile.maximumChunk)
        var issued: UInt64 = 0
        var expected: UInt64 = 0
        var arrived: [UInt64: GuestFileChunk] = [:]
        let reachedEnd = try await withThrowingTaskGroup(of: (UInt64, GuestFileChunk).self) { group in
            func issue() {
                let offset = issued
                let length = Int(min(chunk, limit - offset))
                issued += UInt64(length)
                group.addTask { (offset, try await readFile(path, offset: start + offset, length: length, in: id)) }
            }
            for _ in 0..<GuestFile.transferDepth where issued < limit {
                issue()
            }
            while let (offset, piece) = try await group.next() {
                try Task.checkCancellation()
                arrived[offset] = piece
                while let next = arrived.removeValue(forKey: expected) {
                    try await receive(next.data)
                    expected += UInt64(next.data.count)
                    if next.isEnd {
                        group.cancelAll()
                        return true
                    }
                }
                if issued < limit {
                    issue()
                }
            }
            return false
        }
        if reachedEnd || expected < limit { return reachedEnd }
        // The file may end exactly at the limit; one more byte tells.
        return try await readFile(path, offset: start + expected, length: 1, in: id).data.isEmpty
    }

    // The first chunk creates the file, with its mode and owner; the rest follow several at a time. Returns the size.
    @discardableResult
    public func writeFile(
        _ path: String,
        mode: UInt16? = nil,
        owner: String? = nil,
        in id: VirtualMachineID,
        from next: () async throws -> Data?
    ) async throws -> UInt64 {
        let first = try await next() ?? Data()
        var pieces = Self.pieces(of: first)
        try await writeFile(
            GuestFileWrite(
                path: path, offset: 0, data: pieces.isEmpty ? Data() : pieces.removeFirst(), truncates: true,
                mode: mode, owner: owner),
            in: id)
        var offset = UInt64(min(first.count, GuestFile.maximumChunk))
        try await withThrowingTaskGroup(of: Void.self) { group in
            var running = 0
            while true {
                try Task.checkCancellation()
                if pieces.isEmpty {
                    guard let data = try await next() else { break }
                    pieces = Self.pieces(of: data)
                    continue
                }
                if running == GuestFile.transferDepth {
                    try await group.next()
                    running -= 1
                }
                let piece = pieces.removeFirst()
                let at = offset
                offset += UInt64(piece.count)
                group.addTask {
                    try await writeFile(GuestFileWrite(path: path, offset: at, data: piece, truncates: false), in: id)
                }
                running += 1
            }
            try await group.waitForAll()
        }
        return offset
    }

    private static func pieces(of data: Data) -> [Data] {
        stride(from: 0, to: data.count, by: GuestFile.maximumChunk).map { start in
            Data(data[data.startIndex + start..<data.startIndex + min(start + GuestFile.maximumChunk, data.count)])
        }
    }
}

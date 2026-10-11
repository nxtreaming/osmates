import Foundation
import OSMatesDomain

// GuestFile.transferDepth chunks in flight, as a file moves (ADR-0016) and a part of the clipboard (ADR-0045).
public enum ChunkPipeline {
    // The bytes from `start` to `total`, put together in order. `read` gets each chunk's offset and length.
    public static func read(
        from start: Int, to total: Int, by chunk: Int,
        _ read: @escaping @Sendable (_ offset: Int, _ length: Int) async throws -> Data
    ) async throws -> Data {
        var data = Data(capacity: max(0, total - start))
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var offsets = stride(from: start, to: total, by: chunk).makeIterator()
            var arrived: [Int: Data] = [:]
            func issue() {
                guard let offset = offsets.next() else { return }
                group.addTask { (offset, try await read(offset, min(chunk, total - offset))) }
            }
            for _ in 0..<GuestFile.transferDepth {
                issue()
            }
            while let (offset, piece) = try await group.next() {
                arrived[offset] = piece
                while let next = arrived.removeValue(forKey: start + data.count) {
                    data.append(next)
                }
                issue()
            }
        }
        return data
    }

    // `write` gets each chunk with its offset, in any order.
    public static func write(
        _ data: Data, by chunk: Int, _ write: @escaping @Sendable (_ offset: Int, _ piece: Data) async throws -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var running = 0
            for offset in stride(from: 0, to: data.count, by: chunk) {
                if running == GuestFile.transferDepth {
                    try await group.next()
                    running -= 1
                }
                let start = data.startIndex + offset
                let piece = data.subdata(in: start..<min(start + chunk, data.endIndex))
                group.addTask { try await write(offset, piece) }
                running += 1
            }
            try await group.waitForAll()
        }
    }
}

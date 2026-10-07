import Foundation
import OSMatesDomain

// No message carries more than one chunk (ADR-0016).
extension VirtualMachineService {
    // Returns whether the whole file was read.
    public func readFile(
        _ path: String,
        in id: VirtualMachineID,
        limit: UInt64 = .max,
        receive: (Data) throws -> Void
    ) async throws -> Bool {
        var offset: UInt64 = 0
        while offset < limit {
            let length = Int(min(UInt64(GuestFile.maximumChunk), limit - offset))
            let chunk = try await readFile(path, offset: offset, length: length, in: id)
            try receive(chunk.data)
            offset += UInt64(chunk.data.count)
            if chunk.isEnd { return true }
        }
        // The file may end exactly at the limit; one more byte tells.
        return try await readFile(path, offset: offset, length: 1, in: id).data.isEmpty
    }

    public func writeFile(
        _ path: String,
        mode: UInt16? = nil,
        owner: String? = nil,
        in id: VirtualMachineID,
        from next: () throws -> Data?
    ) async throws {
        var offset: UInt64 = 0
        var created = false
        func write(_ piece: Data) async throws {
            try await writeFile(
                GuestFileWrite(
                    path: path, offset: offset, data: piece, truncates: !created, mode: created ? nil : mode,
                    owner: created ? nil : owner),
                in: id)
            created = true
            offset += UInt64(piece.count)
        }
        while let data = try next() {
            var start = data.startIndex
            while start < data.endIndex {
                let end = min(start + GuestFile.maximumChunk, data.endIndex)
                try await write(Data(data[start..<end]))
                start = end
            }
        }
        if !created {
            try await write(Data())
        }
    }
}

import Foundation

@testable import OSMatesGPU

// Requests as a driver writes them, and guest RAM a backing points into.
enum GPURequests {
    // A ring index sets VIRTIO_GPU_FLAG_INFO_RING_IDX beside the fence's flag.
    static func header(_ type: UInt32, fence: UInt64? = nil, context: UInt32 = 0, ring: UInt8? = nil) -> [UInt8] {
        let flags: UInt32 = (fence == nil ? 0 : 1) | (ring == nil ? 0 : 2)
        return words(type, flags) + bytes(fence ?? 0) + words(context, UInt32(ring ?? 0))
    }

    static func words(_ values: UInt32...) -> [UInt8] {
        values.flatMap { bytes($0) }
    }

    static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian, Array.init)
    }

    static func request(_ bytes: [UInt8]) -> GPURequest {
        do {
            return try GPURequest(Data(bytes))
        } catch {
            fatalError("a test's request did not decode: \(error)")
        }
    }

    static func create2D(
        _ id: UInt32, format: UInt32 = 2, width: UInt32 = 64, height: UInt32 = 32, fence: UInt64? = nil
    ) -> GPURequest {
        request(header(0x0101, fence: fence) + words(id, format, width, height))
    }

    // target, format, bind, width, height, depth, array size, last level, samples, flags.
    static func create3D(
        _ id: UInt32, target: UInt32 = 2, format: UInt32 = 1, bind: UInt32 = 1 << 1, width: UInt32 = 64,
        height: UInt32 = 32, depth: UInt32 = 1, arraySize: UInt32 = 1, lastLevel: UInt32 = 0, samples: UInt32 = 0,
        flags: UInt32 = 0, fence: UInt64? = nil
    ) -> GPURequest {
        request(
            header(0x0204, fence: fence)
                + words(id, target, format, bind, width, height, depth, arraySize, lastLevel, samples, flags, 0))
    }

    static func attach(_ id: UInt32, _ entries: [(UInt64, UInt32)], fence: UInt64? = nil) -> GPURequest {
        request(
            header(0x0106, fence: fence) + words(id, UInt32(entries.count))
                + entries.flatMap { bytes($0.0) + words($0.1, 0) })
    }

    static func contextCreate(_ id: UInt32, name: String = "test", contextInit: UInt32 = 0) -> GPURequest {
        let name = Array(name.utf8)
        return request(
            header(0x0200, context: id) + words(UInt32(name.count), contextInit) + name
                + [UInt8](repeating: 0, count: 64 - name.count))
    }

    static func submit(_ context: UInt32, _ commands: [UInt32], fence: UInt64? = nil, ring: UInt8? = nil)
        -> GPURequest
    {
        request(
            header(0x0207, fence: fence, context: context, ring: ring) + words(UInt32(commands.count * 4), 0)
                + commands.flatMap { bytes($0) })
    }

    // blob_mem 1 guest, 2 host, 3 both; flags 1 mappable.
    static func createBlob(
        _ id: UInt32, memory: UInt32 = 2, flags: UInt32 = 1, blob: UInt64 = 1, size: UInt64 = 16384,
        entries: [(UInt64, UInt32)] = [], context: UInt32 = 1, fence: UInt64? = nil
    ) -> GPURequest {
        request(
            header(0x010C, fence: fence, context: context) + words(id, memory, flags, UInt32(entries.count))
                + bytes(blob) + bytes(size) + entries.flatMap { bytes($0.0) + words($0.1, 0) })
    }

    static func mapBlob(_ id: UInt32, at offset: UInt64, fence: UInt64? = nil) -> GPURequest {
        request(header(0x0208, fence: fence) + words(id, 0) + bytes(offset))
    }

    static func unmapBlob(_ id: UInt32) -> GPURequest {
        request(header(0x0209) + words(id, 0))
    }

    static func unref(_ id: UInt32) -> GPURequest {
        request(header(0x0102) + words(id, 0))
    }

    // box (x, y, z, width, height, depth), offset, resource, level, stride, layer stride.
    static func transfer3D(
        _ resource: UInt32, box: [UInt32], level: UInt32 = 0, stride: UInt32 = 0, context: UInt32 = 0,
        toHost: Bool = true, fence: UInt64? = nil
    ) -> GPURequest {
        request(
            header(toHost ? 0x0205 : 0x0206, fence: fence, context: context) + box.flatMap { bytes($0) }
                + bytes(UInt64(0)) + words(resource, level, stride, 0))
    }

    static func type(of reply: Data) -> UInt32 {
        reply.count >= 4 ? reply.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) } : 0
    }

    static func fence(of reply: Data) -> UInt64? {
        guard reply.count >= 24 else { return nil }
        return reply.withUnsafeBytes { bytes in
            UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) & 1 != 0
                ? UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) : nil
        }
    }
}

// A block of host memory posing as guest RAM at `base`.
final class TestRAM: @unchecked Sendable {
    // The memory lives as long as this object, which every region it maps keeps.
    static let base: UInt64 = 0x4000_0000
    let size: Int
    let bytes: UnsafeMutableRawPointer

    init(size: Int = 1 << 20) {
        self.size = size
        bytes = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        bytes.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    }

    deinit {
        bytes.deallocate()
    }

    func map(_ address: UInt64, _ length: Int) -> GPUMemoryRegion? {
        guard address >= Self.base, (1...size).contains(length), address - Self.base <= UInt64(size - length) else {
            return nil
        }
        return GPUMemoryRegion(bytes: bytes + Int(address - Self.base), length: length, owner: self)
    }

    func regions(of request: GPURequest) -> [GPUMemoryRegion]? {
        switch request.command {
        case .attachBacking(_, let entries), .resourceCreateBlob(_, let entries):
            GPUMemoryRegion.map(entries, with: map)
        default:
            nil
        }
    }
}

import Foundation

// Requests as a virtio-gpu driver writes them (VIRTIO 1.4, 5.7.6).
public enum VirtioGPURequests {
    // A ring index sets VIRTIO_GPU_FLAG_INFO_RING_IDX beside the fence's flag.
    public static func header(_ type: UInt32, fence: UInt64? = nil, context: UInt32 = 0, ring: UInt8? = nil)
        -> [UInt8]
    {
        let flags: UInt32 = (fence == nil ? 0 : 1) | (ring == nil ? 0 : 2)
        return words(type, flags) + bytes(fence ?? 0) + words(context, UInt32(ring ?? 0))
    }

    public static func words(_ values: UInt32...) -> [UInt8] {
        values.flatMap { bytes($0) }
    }

    public static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian, Array.init)
    }

    public static func type(of reply: Data) -> UInt32 {
        reply.count >= 4 ? reply.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) } : 0
    }
}

import Foundation

// The numbers of the virtio GPU device (VIRTIO 1.3, 5.7).
public enum GPUProtocol {
    public static let deviceType: UInt16 = 16
    // PCI class display, subclass other: no VGA compatibility.
    public static let pciClass: UInt8 = 0x03
    public static let pciSubclass: UInt8 = 0x80

    public static let virglFeature: UInt32 = 1 << 0
    public static let edidFeature: UInt32 = 1 << 1

    public static let fenceFlag: UInt32 = 1 << 0

    // VIRTIO_GPU_MAX_SCANOUTS: GET_DISPLAY_INFO always answers for 16.
    public static let scanoutSlots = 16
    // virtio_gpu_ctx_create's debug_name.
    public static let largestContextName = 64
    // Entries of one RESOURCE_ATTACH_BACKING: a 1 GiB resource in 4 KiB pages, none of them adjacent.
    public static let largestBacking = 1 << 18
    // The bytes of a GET_EDID reply's EDID.
    public static let edidSpace = 1024

    // VIRGL and VIRGL2, whose capability sets come from the renderer.
    public static let capsets: [UInt32] = [1, 2]

    public enum Command {
        public static let getDisplayInfo: UInt32 = 0x0100
        public static let resourceCreate2D: UInt32 = 0x0101
        public static let resourceUnref: UInt32 = 0x0102
        public static let setScanout: UInt32 = 0x0103
        public static let resourceFlush: UInt32 = 0x0104
        public static let transferToHost2D: UInt32 = 0x0105
        public static let attachBacking: UInt32 = 0x0106
        public static let detachBacking: UInt32 = 0x0107
        public static let getCapsetInfo: UInt32 = 0x0108
        public static let getCapset: UInt32 = 0x0109
        public static let getEDID: UInt32 = 0x010A
        public static let contextCreate: UInt32 = 0x0200
        public static let contextDestroy: UInt32 = 0x0201
        public static let contextAttachResource: UInt32 = 0x0202
        public static let contextDetachResource: UInt32 = 0x0203
        public static let resourceCreate3D: UInt32 = 0x0204
        public static let transferToHost3D: UInt32 = 0x0205
        public static let transferFromHost3D: UInt32 = 0x0206
        public static let submit3D: UInt32 = 0x0207
        public static let updateCursor: UInt32 = 0x0300
        public static let moveCursor: UInt32 = 0x0301
    }
}

public enum GPUResponse {
    public static let noData: UInt32 = 0x1100
    public static let displayInfo: UInt32 = 0x1101
    public static let capsetInfo: UInt32 = 0x1102
    public static let capset: UInt32 = 0x1103
    public static let edid: UInt32 = 0x1104
    public static let unspecified: UInt32 = 0x1200
    public static let outOfMemory: UInt32 = 0x1201
    public static let invalidScanout: UInt32 = 0x1202
    public static let invalidResource: UInt32 = 0x1203
    public static let invalidContext: UInt32 = 0x1204
    public static let invalidParameter: UInt32 = 0x1205
}

// The replies, each a virtio_gpu_ctrl_hdr and what its type carries.
public enum GPUReply {
    // The driver matches a reply by fence and context (5.7.6.7); a ring index needs CONTEXT_INIT, not offered.
    public static func header(_ type: UInt32, for request: GPURequest.Header) -> Data {
        var reply = Data(capacity: GPURequest.Header.size)
        reply.append(littleEndian: type)
        reply.append(littleEndian: request.flags & GPUProtocol.fenceFlag)
        reply.append(littleEndian: request.isFenced ? request.fence : 0)
        reply.append(littleEndian: request.isFenced ? request.context : 0)
        reply.append(contentsOf: [0, 0, 0, 0])
        return reply
    }

    // One enabled scanout of `width` by `height` at the origin.
    public static func displayInfo(for request: GPURequest.Header, width: Int, height: Int) -> Data {
        var reply = header(GPUResponse.displayInfo, for: request)
        for value in [0, 0, UInt32(clamping: width), UInt32(clamping: height), 1, 0] as [UInt32] {
            reply.append(littleEndian: value)
        }
        reply.append(Data(count: 24 * (GPUProtocol.scanoutSlots - 1)))
        return reply
    }

    public static func edid(for request: GPURequest.Header, _ edid: [UInt8]) -> Data {
        var reply = header(GPUResponse.edid, for: request)
        reply.append(littleEndian: UInt32(edid.count))
        reply.append(littleEndian: UInt32(0))
        reply.append(contentsOf: edid.prefix(GPUProtocol.edidSpace))
        reply.append(Data(count: GPUProtocol.edidSpace - min(edid.count, GPUProtocol.edidSpace)))
        return reply
    }

    public static func capsetInfo(for request: GPURequest.Header, id: UInt32, version: UInt32, size: UInt32) -> Data {
        var reply = header(GPUResponse.capsetInfo, for: request)
        for value in [id, version, size, 0] {
            reply.append(littleEndian: value)
        }
        return reply
    }
}

extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

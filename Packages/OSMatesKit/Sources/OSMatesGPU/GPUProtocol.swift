import Foundation

// The numbers of the virtio GPU device (VIRTIO 1.4, 5.7).
public enum GPUProtocol {
    public static let deviceType: UInt16 = 16
    // PCI class display, subclass other: no VGA compatibility.
    public static let pciClass: UInt8 = 0x03
    public static let pciSubclass: UInt8 = 0x80

    public static let fenceFlag: UInt32 = 1 << 0
    // VIRTIO_GPU_FLAG_INFO_RING_IDX: the fence is on `ringIndex` of the request's context.
    public static let ringFlag: UInt32 = 1 << 1
    // A context's rings, 0 to 63.
    public static let rings = 64

    // VIRTIO_GPU_MAX_SCANOUTS: GET_DISPLAY_INFO always answers for 16.
    public static let scanoutSlots = 16
    // virtio_gpu_ctx_create's debug_name.
    public static let largestContextName = 64
    // Entries of one RESOURCE_ATTACH_BACKING: a 1 GiB resource in 4 KiB pages, none of them adjacent.
    public static let largestBacking = 1 << 18
    // The bytes of a GET_EDID reply's EDID.
    public static let edidSpace = 1024

    // VIRTIO_GPU_SHM_ID_HOST_VISIBLE, the region blobs are mapped into.
    public static let hostVisibleRegion: UInt8 = 1
    // The Mac's page, which every mapping into the guest's region keeps to: a blob's size and offset in it.
    public static let blobAlignment: UInt32 = 16384
    // The page a driver that takes no BLOB_ALIGNMENT places and sizes blobs on.
    public static let driverPage: UInt64 = 4096
    // VIRTIO_GPU_MAP_CACHE_CACHED, _UNCACHED and _WC, what a map's reply may tell the guest.
    public static let cacheModes: Set<UInt32> = [1, 2, 3]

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
        public static let resourceCreateBlob: UInt32 = 0x010C
        public static let setScanoutBlob: UInt32 = 0x010D
        public static let contextCreate: UInt32 = 0x0200
        public static let contextDestroy: UInt32 = 0x0201
        public static let contextAttachResource: UInt32 = 0x0202
        public static let contextDetachResource: UInt32 = 0x0203
        public static let resourceCreate3D: UInt32 = 0x0204
        public static let transferToHost3D: UInt32 = 0x0205
        public static let transferFromHost3D: UInt32 = 0x0206
        public static let submit3D: UInt32 = 0x0207
        public static let resourceMapBlob: UInt32 = 0x0208
        public static let resourceUnmapBlob: UInt32 = 0x0209
        public static let updateCursor: UInt32 = 0x0300
        public static let moveCursor: UInt32 = 0x0301
    }

    // Capability sets: what a context created with one runs.
    public enum Capset {
        public static let virgl: UInt32 = 1
        public static let virgl2: UInt32 = 2
        public static let venus: UInt32 = 4
        // Direct3D 11 for a Windows 3D driver's user-mode driver, which the render server runs on DXMT.
        public static let direct3D: UInt32 = 7
        // virtio_gpu_ctx_create's context_init: the capset in its low byte, no flags beyond.
        public static let mask: UInt32 = 0xFF

        // Bits of the Direct3D set's capability word, which follows its wire format: Direct3D 12, and DXIL shaders,
        // which a Direct3D 12 backend takes.
        public static let direct3D12: UInt32 = 1 << 0
        public static let dxil: UInt32 = 1 << 6

        // As Linux's dmesg and the worker's log name them.
        public static func name(of id: UInt32) -> String {
            switch id {
            case virgl: "VIRGL"
            case virgl2: "VIRGL2"
            case venus: "VENUS"
            case direct3D: "D3D"
            default: "\(id)"
            }
        }
    }
}

// The device's feature bits (5.7.3) of the first 32.
public struct GPUFeatures: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let virgl = GPUFeatures(rawValue: 1 << 0)
    public static let edid = GPUFeatures(rawValue: 1 << 1)
    public static let resourceBlob = GPUFeatures(rawValue: 1 << 3)
    public static let contextInit = GPUFeatures(rawValue: 1 << 4)
    public static let blobAlignment = GPUFeatures(rawValue: 1 << 5)

    // What this device offers.
    public static let offered: GPUFeatures = [.virgl, .edid, .resourceBlob, .contextInit, .blobAlignment]
    // A driver's before it negotiated, as one before blob resources took them.
    public static let unnegotiated: GPUFeatures = [.virgl, .edid]
    // What a driver takes before it gets a context in the render server, Venus' or Direct3D's.
    public static let serverContexts: GPUFeatures = [.resourceBlob, .contextInit]
}

public enum GPUResponse {
    public static let noData: UInt32 = 0x1100
    public static let displayInfo: UInt32 = 0x1101
    public static let capsetInfo: UInt32 = 0x1102
    public static let capset: UInt32 = 0x1103
    public static let edid: UInt32 = 0x1104
    public static let mapInfo: UInt32 = 0x1106
    public static let unspecified: UInt32 = 0x1200
    public static let outOfMemory: UInt32 = 0x1201
    public static let invalidScanout: UInt32 = 0x1202
    public static let invalidResource: UInt32 = 0x1203
    public static let invalidContext: UInt32 = 0x1204
    public static let invalidParameter: UInt32 = 0x1205
}

// A scanout's rectangle in GET_DISPLAY_INFO's reply: where the device places it beside the others, its size, and
// whether a monitor is connected to it, which VIRTIO calls `enabled` (ADR-0226).
public struct GPUScanoutMode: Equatable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var enabled: Bool

    public init(x: Int, y: Int, width: Int, height: Int, enabled: Bool = true) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.enabled = enabled
    }
}

// The replies, each a virtio_gpu_ctrl_hdr and what its type carries.
public enum GPUReply {
    // The driver matches a reply by its fence alone (5.7.6.7), so it carries no ring index, as QEMU's do not.
    public static func header(_ type: UInt32, for request: GPURequest.Header) -> Data {
        var reply = Data(capacity: GPURequest.Header.size)
        reply.append(littleEndian: type)
        reply.append(littleEndian: request.flags & GPUProtocol.fenceFlag)
        reply.append(littleEndian: request.isFenced ? request.fence : 0)
        reply.append(littleEndian: request.isFenced ? request.context : 0)
        reply.append(contentsOf: [0, 0, 0, 0])
        return reply
    }

    // An enabled scanout for each mode, in order, and the other slots disabled (5.7.6.8).
    public static func displayInfo(for request: GPURequest.Header, scanouts: [GPUScanoutMode]) -> Data {
        var reply = header(GPUResponse.displayInfo, for: request)
        let shown = scanouts.prefix(GPUProtocol.scanoutSlots)
        for mode in shown {
            let values =
                [mode.x, mode.y, mode.width, mode.height].map { UInt32(clamping: $0) } + [mode.enabled ? 1 : 0, 0]
            for value in values {
                reply.append(littleEndian: value)
            }
        }
        reply.append(Data(count: 24 * (GPUProtocol.scanoutSlots - shown.count)))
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

    // virtio_gpu_resp_map_info: how the guest caches the memory it now sees.
    public static func mapInfo(for request: GPURequest.Header, cache: UInt32) -> Data {
        var reply = header(GPUResponse.mapInfo, for: request)
        reply.append(littleEndian: cache)
        reply.append(littleEndian: UInt32(0))
        return reply
    }
}

extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

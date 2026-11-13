import Foundation

// Reads a configuration descriptor back as a host's driver would, from the bytes alone: the device's own tables are
// not used, so a descriptor the device writes wrong reads wrong here (USB 2.0 9.6, UVC 1.5 3).
struct UVCDescriptorDecoder {
    struct Frame: Equatable {
        var index: UInt8
        var width: Int
        var height: Int
        var maxFrameSize: UInt32
        var defaultInterval: UInt32
        var intervals: [UInt32]
    }

    struct Format: Equatable {
        // VS_FORMAT_MJPEG or VS_FORMAT_UNCOMPRESSED.
        var subtype: UInt8
        var index: UInt8
        var defaultFrame: UInt8
        var guid: [UInt8]?
        var bitsPerPixel: UInt8?
        var frames: [Frame] = []
        var colorMatching: [UInt8]?
    }

    enum Failure: Error, Equatable {
        case malformed(String)
    }

    var totalLength = 0
    var interfaceCount = 0
    var association: [UInt8] = []
    var interfaces: [[UInt8]] = []
    var uvcVersion: UInt16 = 0
    var controlTotal = 0
    var controlMeasured = 0
    var collection: [UInt8] = []
    var cameraTerminal: [UInt8] = []
    var outputTerminal: [UInt8] = []
    var streamingTotal = 0
    var streamingMeasured = 0
    var inputHeader: [UInt8] = []
    var formats: [Format] = []
    var endpoints: [[UInt8]] = []

    init(_ bytes: [UInt8]) throws {
        guard bytes.count >= 9, bytes[0] == 9, bytes[1] == 2 || bytes[1] == 7 else {
            throw Failure.malformed("no configuration header")
        }
        totalLength = Int(bytes[2]) | Int(bytes[3]) << 8
        interfaceCount = Int(bytes[4])
        guard totalLength == bytes.count else {
            throw Failure.malformed("wTotalLength \(totalLength) of \(bytes.count)")
        }
        var offset = 9
        var interface: UInt8?
        while offset < bytes.count {
            let length = Int(bytes[offset])
            guard length >= 2, offset + length <= bytes.count else {
                throw Failure.malformed("a descriptor at \(offset)")
            }
            let descriptor = Array(bytes[offset..<offset + length])
            try read(descriptor, interface: &interface)
            offset += length
        }
    }

    private mutating func read(_ d: [UInt8], interface: inout UInt8?) throws {
        func u16(_ at: Int) -> Int { Int(d[at]) | Int(d[at + 1]) << 8 }
        func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
        switch d[1] {
        case 0x0B:
            association = d
        case 0x04:
            interfaces.append(d)
            interface = d[2]
        case 0x05:
            endpoints.append(d)
        case 0x24 where interface == 0:
            controlMeasured += d.count
            switch d[2] {
            case 0x01:
                uvcVersion = UInt16(u16(3))
                controlTotal = u16(5)
                collection = Array(d[12..<12 + Int(d[11])])
            case 0x02: cameraTerminal = d
            case 0x03: outputTerminal = d
            default: throw Failure.malformed("VC subtype \(d[2])")
            }
        case 0x24 where interface == 1:
            streamingMeasured += d.count
            switch d[2] {
            case 0x01:
                inputHeader = d
                streamingTotal = u16(4)
            case 0x06:
                formats.append(Format(subtype: d[2], index: d[3], defaultFrame: d[6]))
            case 0x04:
                formats.append(
                    Format(subtype: d[2], index: d[3], defaultFrame: d[22], guid: Array(d[5..<21]), bitsPerPixel: d[21])
                )
            case 0x05, 0x07:
                guard let last = formats.indices.last, d[2] == formats[last].subtype + 1 else {
                    throw Failure.malformed("a frame without its format")
                }
                let count = Int(d[25])
                guard d.count == 26 + 4 * count else { throw Failure.malformed("a frame of \(d.count) bytes") }
                formats[last].frames.append(
                    Frame(
                        index: d[3], width: u16(5), height: u16(7), maxFrameSize: u32(17), defaultInterval: u32(21),
                        intervals: (0..<count).map { u32(26 + 4 * $0) }))
            case 0x0D:
                guard let last = formats.indices.last else { throw Failure.malformed("color matching first") }
                formats[last].colorMatching = Array(d[3...])
            default: throw Failure.malformed("VS subtype \(d[2])")
            }
        default:
            throw Failure.malformed("descriptor type \(d[1])")
        }
    }
}

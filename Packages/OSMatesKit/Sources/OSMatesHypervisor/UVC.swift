import Foundation
import OSMatesDomain

// The parts of the camera device that hold no state of their own (ADR-0198). Sections are UVC 1.5's (UVC), and its
// MJPEG and uncompressed payload specifications' (MJPEG, Uncompressed).

// The Video Probe and Commit Controls' block, UVC 4.3.1.1: 48 bytes at bcdUVC 1.5, little-endian.
struct UVCStreamControl: Equatable, Sendable {
    static let length = 48
    // UVC 1.0's and 1.1's lengths, which a host of theirs may send.
    static let lengths: Set<Int> = [26, 34, 48]

    var hint: UInt16 = 0
    var formatIndex: UInt8 = 0
    var frameIndex: UInt8 = 0
    // In 100 ns units.
    var frameInterval: UInt32 = 0
    var keyFrameRate: UInt16 = 0
    var pFrameRate: UInt16 = 0
    var compressionQuality: UInt16 = 0
    var compressionWindowSize: UInt16 = 0
    var delay: UInt16 = 0
    var maxVideoFrameSize: UInt32 = 0
    var maxPayloadTransferSize: UInt32 = 0
    var clockFrequency: UInt32 = 0
    var framingInfo: UInt8 = 0
    var preferredVersion: UInt8 = 0
    var minVersion: UInt8 = 0
    var maxVersion: UInt8 = 0
    // bUsage to bmLayoutPerStream, which only UVC 1.5's frame-based codecs use.
    var usage: UInt8 = 0
    var bitDepthLuma: UInt8 = 0
    var settings: UInt8 = 0
    var maxReferenceFrames: UInt8 = 0
    var rateControlModes: UInt16 = 0
    var layoutPerStream: UInt64 = 0

    init() {}

    // Fields past the end of a shorter block read as zero.
    init(_ bytes: Data) {
        var padded = [UInt8](bytes.prefix(Self.length))
        padded += [UInt8](repeating: 0, count: Self.length - padded.count)
        func u16(_ at: Int) -> UInt16 { UInt16(padded[at]) | UInt16(padded[at + 1]) << 8 }
        func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
        hint = u16(0)
        formatIndex = padded[2]
        frameIndex = padded[3]
        frameInterval = u32(4)
        keyFrameRate = u16(8)
        pFrameRate = u16(10)
        compressionQuality = u16(12)
        compressionWindowSize = u16(14)
        delay = u16(16)
        maxVideoFrameSize = u32(18)
        maxPayloadTransferSize = u32(22)
        clockFrequency = u32(26)
        framingInfo = padded[30]
        preferredVersion = padded[31]
        minVersion = padded[32]
        maxVersion = padded[33]
        usage = padded[34]
        bitDepthLuma = padded[35]
        settings = padded[36]
        maxReferenceFrames = padded[37]
        rateControlModes = u16(38)
        layoutPerStream = UInt64(u32(40)) | UInt64(u32(44)) << 32
    }

    var bytes: Data {
        var bytes = USBDescriptor.le(hint) + [formatIndex, frameIndex] + USBDescriptor.le32(frameInterval)
        bytes += USBDescriptor.le(keyFrameRate) + USBDescriptor.le(pFrameRate) + USBDescriptor.le(compressionQuality)
        bytes += USBDescriptor.le(compressionWindowSize) + USBDescriptor.le(delay)
        bytes += USBDescriptor.le32(maxVideoFrameSize) + USBDescriptor.le32(maxPayloadTransferSize)
        bytes += USBDescriptor.le32(clockFrequency) + [framingInfo, preferredVersion, minVersion, maxVersion]
        bytes += [usage, bitDepthLuma, settings, maxReferenceFrames] + USBDescriptor.le(rateControlModes)
        bytes += USBDescriptor.le32(UInt32(truncatingIfNeeded: layoutPerStream))
        bytes += USBDescriptor.le32(UInt32(truncatingIfNeeded: layoutPerStream >> 32))
        return Data(bytes)
    }

    // The default format's default frame at its default interval, as GET_DEF gives it.
    static var standard: UVCStreamControl {
        var proposal = UVCStreamControl()
        proposal.formatIndex = 1
        // Only success is possible for the device's own default.
        guard case .success(let control) = UVCFormats.negotiate(proposal) else { return proposal }
        return control
    }
}

// The Request Error Code Control's codes, UVC 4.2.1.2.
enum UVCRequestError: UInt8, Error, Sendable {
    case none = 0x00
    case notReady = 0x01
    case wrongState = 0x02
    case outOfRange = 0x04
    case invalidUnit = 0x05
    case invalidControl = 0x06
    case invalidRequest = 0x07
}

struct UVCFrame: Equatable, Sendable {
    var width: Int
    var height: Int
    // The intervals it offers in 100 ns units, shortest first, and the one it starts at.
    var intervals: [UInt32]
    var defaultInterval: UInt32

    // Two bytes a pixel, which a JPEG of the frame never reaches.
    var maxFrameSize: Int { width * height * 2 }
}

struct UVCFormat: Equatable, Sendable {
    var format: CameraStream.Format
    var frames: [UVCFrame]
    // From 1, as the descriptors count.
    var defaultFrame: Int
}

// A stream the guest committed: what the Mac's camera feeds it, and how often a frame goes.
struct UVCCommittedStream: Equatable, Sendable {
    var stream: CameraStream
    var interval: Duration
    var maxFrameSize: Int
}

enum UVCFormats {
    // 30 and 15 frames a second, and 10 and 5 for the large uncompressed frame.
    static let thirty: UInt32 = 333_333
    static let fifteen: UInt32 = 666_666
    static let ten: UInt32 = 1_000_000
    static let five: UInt32 = 2_000_000

    // MJPEG first, which every size takes at 30 frames a second; YUY2 only at the sizes and rates USB 2.0's bulk
    // bandwidth carries, at most 18.4 MB/s of its 53.
    static let all: [UVCFormat] = [
        UVCFormat(
            format: .mjpeg,
            frames: [
                UVCFrame(width: 1280, height: 720, intervals: [thirty, fifteen], defaultInterval: thirty),
                UVCFrame(width: 1920, height: 1080, intervals: [thirty, fifteen], defaultInterval: thirty),
                UVCFrame(width: 640, height: 480, intervals: [thirty, fifteen], defaultInterval: thirty),
                UVCFrame(width: 640, height: 360, intervals: [thirty, fifteen], defaultInterval: thirty),
            ], defaultFrame: 1),
        UVCFormat(
            format: .yuy2,
            frames: [
                UVCFrame(width: 640, height: 480, intervals: [thirty, fifteen], defaultInterval: thirty),
                UVCFrame(width: 640, height: 360, intervals: [thirty, fifteen], defaultInterval: thirty),
                UVCFrame(width: 1280, height: 720, intervals: [ten, five], defaultInterval: ten),
            ], defaultFrame: 1),
    ]

    // MJPEG's frames are JPEGs, of 4:2:0 or 4:2:2 YCbCr as JFIF has them (MJPEG 2.1); YUY2's are BT.601 limited range.
    static let clockFrequency: UInt32 = 48_000_000

    // UVC 4.3.1.1.1: a format and frame the device has, the interval of the frame's nearest the one asked, or its
    // default for none; the sizes and framing are the device's to fill.
    static func negotiate(_ proposal: UVCStreamControl) -> Result<UVCStreamControl, UVCRequestError> {
        guard (1...all.count).contains(Int(proposal.formatIndex)) else { return .failure(.outOfRange) }
        let format = all[Int(proposal.formatIndex) - 1]
        let frameIndex = proposal.frameIndex == 0 ? format.defaultFrame : Int(proposal.frameIndex)
        guard (1...format.frames.count).contains(frameIndex) else { return .failure(.outOfRange) }
        let frame = format.frames[frameIndex - 1]
        let interval =
            proposal.frameInterval == 0
            ? frame.defaultInterval
            : frame.intervals.min { distance($0, proposal.frameInterval) < distance($1, proposal.frameInterval) }
                ?? frame.defaultInterval
        var control = UVCStreamControl()
        control.hint = proposal.hint
        control.formatIndex = proposal.formatIndex
        control.frameIndex = UInt8(frameIndex)
        control.frameInterval = interval
        control.maxVideoFrameSize = UInt32(frame.maxFrameSize)
        // One payload a frame, header and all, on the bulk endpoint.
        control.maxPayloadTransferSize = UInt32(frame.maxFrameSize + USBVideoDevice.headerLength)
        control.clockFrequency = clockFrequency
        // FID required and EOF present (UVC 4.3.1.1, bmFramingInfo).
        control.framingInfo = 0x03
        return .success(control)
    }

    private static func distance(_ a: UInt32, _ b: UInt32) -> UInt32 {
        a > b ? a - b : b - a
    }

    // GET_MIN and GET_MAX: the probe's format and frame at its shortest or longest interval (UVC 4.3.1.1.1).
    static func bound(of control: UVCStreamControl, longest: Bool) -> UVCStreamControl {
        guard let (_, frame) = frame(of: control) else { return control }
        var bound = control
        bound.frameInterval = (longest ? frame.intervals.last : frame.intervals.first) ?? control.frameInterval
        return bound
    }

    static func frame(of control: UVCStreamControl) -> (UVCFormat, UVCFrame)? {
        guard (1...all.count).contains(Int(control.formatIndex)) else { return nil }
        let format = all[Int(control.formatIndex) - 1]
        guard (1...format.frames.count).contains(Int(control.frameIndex)) else { return nil }
        return (format, format.frames[Int(control.frameIndex) - 1])
    }

    static func stream(of control: UVCStreamControl) -> UVCCommittedStream? {
        guard let (format, frame) = frame(of: control), control.frameInterval > 0 else { return nil }
        let interval = Duration.nanoseconds(Int64(control.frameInterval) * 100)
        let rate = Int((10_000_000 / Double(control.frameInterval)).rounded())
        return UVCCommittedStream(
            stream: CameraStream(
                format: format.format, width: frame.width, height: frame.height, framesPerSecond: rate),
            interval: interval, maxFrameSize: frame.maxFrameSize)
    }
}

// When the next frame may go, by the guest's counter, at the committed interval. A frame more than an interval late
// starts the count again, so a guest that was held gets no burst of frames.
struct FramePacer: Equatable, Sendable {
    let interval: Duration
    private(set) var next: Duration?

    init(interval: Duration) {
        self.interval = interval
    }

    func isDue(at now: Duration) -> Bool {
        next.map { now >= $0 } ?? true
    }

    mutating func sent(at now: Duration) {
        guard let due = next else {
            next = now + interval
            return
        }
        let following = due + interval
        next = following <= now ? now + interval : following
    }
}

// UVC 2.4.3.3: bHeaderLength, then bmHeaderInfo with FID, EOF and EOH.
enum UVCPayloadHeader {
    static let frameID: UInt8 = 0x01
    static let endOfFrame: UInt8 = 0x02
    static let endOfHeader: UInt8 = 0x80

    static func make(frameID: Bool, endOfFrame: Bool) -> Data {
        Data([
            UInt8(USBVideoDevice.headerLength),
            endOfHeader | (frameID ? Self.frameID : 0) | (endOfFrame ? Self.endOfFrame : 0),
        ])
    }
}

// The descriptors, UVC 3 and USB 2.0 9.6.
enum UVCDescriptors {
    static let product = "OSMates Camera"
    static let bcdUVC: UInt16 = 0x0150
    // The Camera Terminal and the Output Terminal, the only entities (UVC 3.7.2.2, 3.7.2.3).
    static let cameraTerminal: UInt8 = 1
    static let outputTerminal: UInt8 = 2
    static let controlInterface: UInt8 = 0
    static let streamingInterface: UInt8 = 1
    // YUY2's GUID in the uncompressed payload specification, 32595559-0000-0010-8000-00AA00389B71.
    static let yuy2: [UInt8] = [
        0x59, 0x55, 0x59, 0x32, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71,
    ]

    // A composite device whose function an IAD describes, class EF/02/01, as a video interface collection needs (UVC
    // 2.4.1).
    static let device: [UInt8] =
        [18, 1] + USBDescriptor.le(0x0200) + [0xEF, 0x02, 0x01, 64]
        + USBDescriptor.le(DeviceIdentifiers.camera.vendor) + USBDescriptor.le(DeviceIdentifiers.camera.product)
        + USBDescriptor.le(0x0100) + [1, 2, 3, 1]

    static let qualifier: [UInt8] = [10, 6] + USBDescriptor.le(0x0200) + [0xEF, 0x02, 0x01, 64, 1, 0]

    // At high speed, or at full speed as the other-speed configuration, whose bulk packets are 64 bytes.
    static func configuration(type: UInt8, highSpeed: Bool) -> [UInt8] {
        // UVC 3.6: IAD of the video interface collection, protocol PC_PROTOCOL_UNDEFINED.
        let association: [UInt8] = [8, 0x0B, controlInterface, 2, 0x0E, 0x03, 0x00, 2]
        // UVC 3.7.1: no status endpoint, protocol PC_PROTOCOL_15.
        let control: [UInt8] = [9, 4, controlInterface, 0, 0, 0x0E, 0x01, 0x01, 2]
        let camera: [UInt8] =
            [18, 0x24, 0x02, cameraTerminal] + USBDescriptor.le(0x0201) + [0, 0] + USBDescriptor.le(0)
            + USBDescriptor.le(0) + USBDescriptor.le(0) + [3, 0, 0, 0]
        let output: [UInt8] = [9, 0x24, 0x03, outputTerminal] + USBDescriptor.le(0x0101) + [0, cameraTerminal, 0]
        let header: [UInt8] =
            [13, 0x24, 0x01] + USBDescriptor.le(bcdUVC) + USBDescriptor.le(UInt16(13 + camera.count + output.count))
            + USBDescriptor.le32(UVCFormats.clockFrequency) + [1, streamingInterface]
        let streaming: [UInt8] = [9, 4, streamingInterface, 0, 1, 0x0E, 0x02, 0x01, 0]
        let formats = UVCFormats.all.enumerated().flatMap { index, format in
            Self.format(format, index: UInt8(index + 1))
        }
        let count = UInt8(UVCFormats.all.count)
        let inputHeaderLength = 13 + Int(count)
        // UVC 3.9.2.1: one format a control byte, none of whose controls the device has.
        let inputHeader: [UInt8] =
            [UInt8(inputHeaderLength), 0x24, 0x01, count]
            + USBDescriptor.le(UInt16(inputHeaderLength + formats.count))
            + [USBVideoDevice.endpoint, 0, outputTerminal, 0, 0, 0, 1] + [UInt8](repeating: 0, count: Int(count))
        let endpoint: [UInt8] = [7, 5, USBVideoDevice.endpoint, 0x02] + USBDescriptor.le(highSpeed ? 512 : 64) + [0]
        let body =
            association + control + header + camera + output + streaming + inputHeader + formats + endpoint
        // Bus-powered, 200 mA.
        return [9, type] + USBDescriptor.le(UInt16(9 + body.count)) + [2, 1, 0, 0x80, 100] + body
    }

    // A format, its frames and its color matching (UVC 3.9.2.6): BT.709 primaries and transfer, BT.601 matrix.
    private static func format(_ format: UVCFormat, index: UInt8) -> [UInt8] {
        let count = UInt8(format.frames.count)
        let head: [UInt8]
        let frameSubtype: UInt8
        switch format.format {
        case .mjpeg:
            // MJPEG 3.1.1: fixed-size samples.
            head = [11, 0x24, 0x06, index, count, 0x01, UInt8(format.defaultFrame), 0, 0, 0, 0]
            frameSubtype = 0x07
        case .yuy2:
            // Uncompressed 3.1.1: 16 bits a pixel.
            head = [27, 0x24, 0x04, index, count] + yuy2 + [16, UInt8(format.defaultFrame), 0, 0, 0, 0]
            frameSubtype = 0x05
        }
        let frames = format.frames.enumerated().flatMap { offset, frame -> [UInt8] in
            let bits = UInt32(frame.width * frame.height * 16)
            let fastest = 10_000_000 / (frame.intervals.first ?? frame.defaultInterval)
            let slowest = 10_000_000 / (frame.intervals.last ?? frame.defaultInterval)
            // MJPEG 3.1.2, Uncompressed 3.1.2: discrete intervals.
            return [UInt8(26 + 4 * frame.intervals.count), 0x24, frameSubtype, UInt8(offset + 1), 0]
                + USBDescriptor.le(UInt16(frame.width)) + USBDescriptor.le(UInt16(frame.height))
                + USBDescriptor.le32(bits * slowest) + USBDescriptor.le32(bits * fastest)
                + USBDescriptor.le32(UInt32(frame.maxFrameSize)) + USBDescriptor.le32(frame.defaultInterval)
                + [UInt8(frame.intervals.count)] + frame.intervals.flatMap(USBDescriptor.le32)
        }
        return head + frames + [6, 0x24, 0x0D, 1, 1, 4]
    }

    static func descriptor(type: UInt8, index: UInt8, serial: String) -> [UInt8]? {
        switch type {
        case 1: device
        case 2 where index == 0: configuration(type: 2, highSpeed: true)
        case 3:
            USBDescriptor.string(index, of: [USBDescriptor.manufacturer, product, serial]).map { [UInt8]($0) }
        case 6: qualifier
        case 7 where index == 0: configuration(type: 7, highSpeed: false)
        default: nil
        }
    }
}

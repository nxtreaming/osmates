import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

@Suite struct USBVideoDeviceTests {
    // What the camera's frames come from, and what the device told it.
    final class Source: USBVideoSource, Sendable {
        let state = Mutex((streams: [CameraStream](), stops: 0, frame: Data?.none, reads: 0))

        func streamStarted(_ stream: CameraStream, reading: Bool) {
            state.withLock { $0.streams.append(stream) }
        }

        func streamStopped() {
            state.withLock { $0.stops += 1 }
        }

        func frame() -> Data? {
            state.withLock {
                $0.reads += 1
                return $0.frame
            }
        }
    }

    // The guest's counter and the wakes the device asks for, which a test runs by advancing it.
    final class Timeline: Sendable {
        let state = Mutex((now: Duration.zero, wakes: [(Duration, @Sendable () -> Void)]()))

        var now: Duration { state.withLock { $0.now } }
        var wakes: [Duration] { state.withLock { $0.wakes.map(\.0) } }

        func after(_ delay: Duration, _ work: @escaping @Sendable () -> Void) {
            state.withLock { $0.wakes.append(($0.now + delay, work)) }
        }

        func advance(to time: Duration) {
            let due = state.withLock { state in
                state.now = time
                let due = state.wakes.filter { $0.0 <= time }.map(\.1)
                state.wakes.removeAll { $0.0 <= time }
                return due
            }
            for work in due { work() }
        }
    }

    // How many times the device woke its port.
    final class Wakes: Sendable {
        let count = Mutex(0)
    }

    let source = Source()
    let timeline = Timeline()
    let woken = Wakes()
    let device: USBVideoDevice

    init() {
        let timeline = timeline
        device = USBVideoDevice(
            source: source, serial: "SERIAL", now: { timeline.now }, after: { timeline.after($0, $1) })
        let woken = woken
        device.connect { woken.count.withLock { $0 += 1 } }
    }

    func get(_ type: UInt8, index: UInt8 = 0, length: UInt16 = 4096) -> [UInt8]? {
        device.control(
            USBSetup(requestType: 0x80, request: 0x06, value: UInt16(type) << 8 | UInt16(index), length: length),
            data: Data()
        ).map { [UInt8]($0) }
    }

    @discardableResult
    func control(
        _ type: UInt8, _ request: UInt8, value: UInt16 = 0, index: UInt16 = 0, length: UInt16 = 0, data: [UInt8] = []
    ) -> Data? {
        device.control(
            USBSetup(requestType: type, request: request, value: value, index: index, length: length), data: Data(data))
    }

    func configure() {
        control(0x00, 0x09, value: 1)
    }

    // VS_PROBE_CONTROL (1) or VS_COMMIT_CONTROL (2) on the streaming interface.
    func set(_ selector: UInt16, _ block: UVCStreamControl, length: Int = 48) -> Data? {
        control(
            0x21, 0x01, value: selector << 8, index: 1, length: UInt16(length), data: Array(block.bytes.prefix(length)))
    }

    func streamControl(_ selector: UInt16, _ request: UInt8 = 0x81) -> UVCStreamControl? {
        control(0xA1, request, value: selector << 8, index: 1, length: 48).map(UVCStreamControl.init)
    }

    var errorCode: UInt8? {
        control(0xA1, 0x81, value: 0x0200, index: 0, length: 1)?.first
    }

    static func proposal(format: UInt8, frame: UInt8, interval: UInt32) -> UVCStreamControl {
        var block = UVCStreamControl()
        block.hint = 1
        block.formatIndex = format
        block.frameIndex = frame
        block.frameInterval = interval
        return block
    }

    // MARK: - Descriptors

    @Test func describesAVideoFunctionOfUVC15() throws {
        #expect(
            get(1) == [18, 1, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 0x09, 0x12, 0x07, 0x00, 0x00, 0x01, 1, 2, 3, 1])
        #expect(get(6) == [10, 6, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 1, 0])
        let decoded = try UVCDescriptorDecoder(try #require(get(2)))
        #expect(decoded.interfaceCount == 2)
        // The IAD of a video interface collection over interfaces 0 and 1.
        #expect(decoded.association == [8, 0x0B, 0, 2, 0x0E, 0x03, 0x00, 2])
        // VideoControl without a status endpoint and VideoStreaming with its bulk endpoint, both PC_PROTOCOL_15.
        #expect(decoded.interfaces == [[9, 4, 0, 0, 0, 0x0E, 0x01, 0x01, 2], [9, 4, 1, 0, 1, 0x0E, 0x02, 0x01, 0]])
        #expect(decoded.uvcVersion == 0x0150)
        #expect(decoded.controlTotal == decoded.controlMeasured)
        #expect(decoded.collection == [1])
        // A camera terminal without controls, and a streaming output terminal fed by it.
        #expect(decoded.cameraTerminal == [18, 0x24, 0x02, 1, 0x01, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0])
        #expect(decoded.outputTerminal == [9, 0x24, 0x03, 2, 0x01, 0x01, 0, 1, 0])
        #expect(decoded.streamingTotal == decoded.streamingMeasured)
        // Two formats, endpoint 0x81, terminal link 2, no still capture, one control byte each, all zero.
        #expect(
            decoded.inputHeader == [15, 0x24, 0x01, 2] + decoded.inputHeader[4...5] + [0x81, 0, 2, 0, 0, 0, 1, 0, 0])
        #expect(decoded.endpoints == [[7, 5, 0x81, 0x02, 0x00, 0x02, 0]])
    }

    @Test func offersMJPEGAndYUY2AtTheSizesAndRatesUSB2Carries() throws {
        let decoded = try UVCDescriptorDecoder(try #require(get(2)))
        let thirty: UInt32 = 333_333
        let fifteen: UInt32 = 666_666
        func frame(_ index: UInt8, _ width: Int, _ height: Int, _ intervals: [UInt32]) -> UVCDescriptorDecoder.Frame {
            .init(
                index: index, width: width, height: height, maxFrameSize: UInt32(width * height * 2),
                defaultInterval: intervals[0], intervals: intervals)
        }
        #expect(decoded.formats.count == 2)
        let mjpeg = decoded.formats[0]
        #expect(mjpeg.subtype == 0x06 && mjpeg.index == 1 && mjpeg.defaultFrame == 1)
        #expect(
            mjpeg.frames == [
                frame(1, 1280, 720, [thirty, fifteen]), frame(2, 1920, 1080, [thirty, fifteen]),
                frame(3, 640, 480, [thirty, fifteen]), frame(4, 640, 360, [thirty, fifteen]),
            ])
        let yuy2 = decoded.formats[1]
        #expect(yuy2.subtype == 0x04 && yuy2.index == 2 && yuy2.bitsPerPixel == 16)
        #expect(yuy2.guid == Array("YUY2".utf8) + [0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71])
        #expect(
            yuy2.frames == [
                frame(1, 640, 480, [thirty, fifteen]), frame(2, 640, 360, [thirty, fifteen]),
                frame(3, 1280, 720, [1_000_000, 2_000_000]),
            ])
        // Every uncompressed rate fits a high-speed bulk endpoint's 53 MB/s with room.
        for frame in yuy2.frames {
            let bytesPerSecond = Double(frame.maxFrameSize) * 10_000_000 / Double(frame.intervals[0])
            #expect(bytesPerSecond < 20_000_000)
        }
        for format in decoded.formats {
            #expect(format.colorMatching == [1, 1, 4])
        }
    }

    @Test func fallsBackTo64BytePacketsAtFullSpeed() throws {
        let decoded = try UVCDescriptorDecoder(try #require(get(7)))
        #expect(decoded.endpoints == [[7, 5, 0x81, 0x02, 64, 0, 0]])
        #expect(get(7)?[1] == 7)
    }

    @Test func namesItself() {
        #expect(get(3, index: 2) == [30, 3] + "OSMates Camera".utf16.flatMap { [UInt8($0), 0] })
        #expect(get(3, index: 3) == [14, 3] + "SERIAL".utf16.flatMap { [UInt8($0), 0] })
        #expect(get(3, index: 4) == nil)
        // The Microsoft OS string descriptor stalls.
        #expect(get(3, index: 0xEE) == nil)
        #expect(get(2, length: 9)?.count == 9)
    }

    // MARK: - Probe and commit (UVC 4.3.1.1)

    @Test func negotiatesTheNearestRateOfAFrameItHas() throws {
        configure()
        #expect(set(1, Self.proposal(format: 2, frame: 3, interval: 400_000)) != nil)
        let probed = try #require(streamControl(1))
        #expect(probed.formatIndex == 2 && probed.frameIndex == 3)
        #expect(probed.frameInterval == 1_000_000)
        #expect(probed.maxVideoFrameSize == 1280 * 720 * 2)
        #expect(probed.maxPayloadTransferSize == 1280 * 720 * 2 + 2)
        #expect(probed.framingInfo == 0x03)
        #expect(probed.hint == 1)
        #expect(errorCode == 0)
        // Zero asks for the frame's default.
        #expect(set(1, Self.proposal(format: 1, frame: 2, interval: 0)) != nil)
        #expect(streamControl(1)?.frameInterval == 333_333)
        #expect(streamControl(1)?.frameIndex == 2)
    }

    @Test func refusesAFormatOrFrameItDoesNotHave() {
        configure()
        #expect(set(1, Self.proposal(format: 3, frame: 1, interval: 333_333)) == nil)
        #expect(errorCode == 0x04)
        #expect(set(1, Self.proposal(format: 2, frame: 4, interval: 333_333)) == nil)
        #expect(errorCode == 0x04)
        #expect(set(1, Self.proposal(format: 0, frame: 1, interval: 333_333)) == nil)
        // A block of another length than UVC 1.0's, 1.1's or 1.5's is no request of the control's.
        #expect(set(1, Self.proposal(format: 1, frame: 1, interval: 333_333), length: 30) == nil)
        #expect(errorCode == 0x07)
        // A UVC 1.1 host's 34 bytes are taken.
        #expect(set(1, Self.proposal(format: 1, frame: 3, interval: 666_666), length: 34) != nil)
        #expect(streamControl(1)?.frameIndex == 3)
        // A request that succeeds clears the code.
        #expect(errorCode == 0)
    }

    @Test func answersTheProbesOtherRequests() throws {
        configure()
        #expect(set(1, Self.proposal(format: 1, frame: 2, interval: 333_333)) != nil)
        #expect(streamControl(1, 0x82)?.frameInterval == 333_333)
        #expect(streamControl(1, 0x83)?.frameInterval == 666_666)
        #expect(streamControl(1, 0x82)?.frameIndex == 2)
        let standard = try #require(streamControl(1, 0x87))
        #expect(standard.formatIndex == 1 && standard.frameIndex == 1 && standard.frameInterval == 333_333)
        #expect(control(0xA1, 0x85, value: 0x0100, index: 1, length: 2) == Data([48, 0]))
        #expect(control(0xA1, 0x86, value: 0x0100, index: 1, length: 1) == Data([0x03]))
        #expect(control(0xA1, 0x86, value: 0x0200, index: 1, length: 1) == Data([0x03]))
        // The commit has no minimum or maximum.
        #expect(streamControl(2, 0x82) == nil)
        #expect(errorCode == 0x07)
        // GET_CUR of the commit before one is the probe's.
        #expect(streamControl(2)?.frameIndex == 2)
    }

    @Test func stallsControlsItDoesNotHave() {
        // Before SET_CONFIGURATION, every class request.
        #expect(streamControl(1) == nil)
        configure()
        #expect(errorCode == 0x02)
        // The terminals have no controls; unit 9 is none of the device's.
        #expect(control(0xA1, 0x81, value: 0x0200, index: 0x0100, length: 2) == nil)
        #expect(errorCode == 0x06)
        #expect(control(0xA1, 0x81, value: 0x0200, index: 0x0900, length: 2) == nil)
        #expect(errorCode == 0x05)
        // VS_STILL_PROBE_CONTROL and power mode are not the device's either.
        #expect(control(0xA1, 0x81, value: 0x0300, index: 1, length: 48) == nil)
        #expect(errorCode == 0x06)
        #expect(control(0xA1, 0x81, value: 0x0100, index: 0, length: 1) == nil)
        #expect(errorCode == 0x06)
    }

    @Test func cutsEveryReplyToItsLength() {
        configure()
        #expect(control(0xA1, 0x81, value: 0x0100, index: 1, length: 26)?.count == 26)
        #expect(control(0xA1, 0x85, value: 0x0100, index: 1, length: 1) == Data([48]))
        #expect(get(2, length: 3)?.count == 3)
    }

    // MARK: - The stream

    func commit(format: UInt8 = 2, frame: UInt8 = 1, interval: UInt32 = 333_333) {
        configure()
        _ = set(1, Self.proposal(format: format, frame: frame, interval: interval))
        _ = set(2, Self.proposal(format: format, frame: frame, interval: interval))
    }

    func read(_ length: Int) -> USBTransfer {
        device.transferIn(endpoint: 1, length: length)
    }

    @Test func aCommitStartsTheStreamItNames() {
        configure()
        #expect(read(512) == .pending)
        commit(format: 2, frame: 3, interval: 1_000_000)
        #expect(
            source.state.withLock { $0.streams }
                == [CameraStream(format: .yuy2, width: 1280, height: 720, framesPerSecond: 10)])
        #expect(streamControl(2)?.frameIndex == 3)
    }

    @Test func eachFrameIsOnePayloadWithItsHeader() throws {
        commit(format: 1, frame: 3, interval: 333_333)
        let jpeg = Data([0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9])
        source.state.withLock { $0.frame = jpeg }
        // Header: two bytes, then FID, EOF and EOH (UVC 2.4.3.3).
        #expect(read(16_384) == .completed(Data([2, 0x83]) + jpeg))
        timeline.advance(to: .microseconds(33_334))
        #expect(read(16_384) == .completed(Data([2, 0x82]) + jpeg))
        timeline.advance(to: .microseconds(66_667))
        #expect(read(16_384) == .completed(Data([2, 0x83]) + jpeg))
    }

    @Test func aPayloadSpansTransfersAndEndsWithAShortOne() {
        commit(format: 1, frame: 3, interval: 333_333)
        // 510 bytes and the header fill one 512-byte transfer exactly: a zero-length packet ends the payload.
        let frame = Data(repeating: 7, count: 510)
        source.state.withLock { $0.frame = frame }
        #expect(read(256) == .completed(Data([2, 0x83]) + frame.prefix(254)))
        #expect(read(256) == .completed(frame.suffix(256)))
        #expect(read(256) == .completed(Data()))
        // The next frame waits for its time.
        #expect(read(256) == .pending)
    }

    @Test func aYUY2FrameFillsTheLargestPayloadWithoutAZeroLengthPacket() {
        commit(format: 2, frame: 2, interval: 333_333)
        let frame = Data(repeating: 0x80, count: 640 * 360 * 2)
        source.state.withLock { $0.frame = frame }
        guard case .completed(let first) = read(frame.count + 2) else {
            Issue.record("no payload")
            return
        }
        #expect(first.count == frame.count + 2)
        #expect(read(512) == .pending)
        // A frame of another size is not the guest's, and waits for the next.
        source.state.withLock { $0.frame = Data(repeating: 0, count: 16) }
        timeline.advance(to: .milliseconds(34))
        #expect(read(512) == .pending)
    }

    // MARK: - Pacing, by the guest's counter

    @Test func framesGoAtTheCommittedRateAndAWakeAsksForTheNext() {
        commit(format: 1, frame: 3, interval: 666_666)
        source.state.withLock { $0.frame = Data([0xFF, 0xD8, 0xFF, 0xD9]) }
        #expect(read(512) != .pending)
        timeline.advance(to: .milliseconds(10))
        #expect(read(512) == .pending)
        #expect(timeline.wakes == [.nanoseconds(66_666_600)])
        // A second NAK asks for no second wake.
        #expect(read(512) == .pending)
        #expect(timeline.wakes.count == 1)
        timeline.advance(to: .milliseconds(67))
        #expect(woken.count.withLock { $0 } == 1)
        #expect(read(512) != .pending)
        #expect(source.state.withLock { $0.reads } == 2)
    }

    @Test func aGuestHeldPastAnIntervalGetsNoBurst() {
        var pacer = FramePacer(interval: .milliseconds(100))
        #expect(pacer.isDue(at: .zero))
        pacer.sent(at: .zero)
        #expect(!pacer.isDue(at: .milliseconds(99)))
        // Late within an interval: the cadence holds.
        pacer.sent(at: .milliseconds(130))
        #expect(pacer.next == .milliseconds(200))
        // Late past an interval: the count starts again from now.
        pacer.sent(at: .milliseconds(450))
        #expect(pacer.next == .milliseconds(550))
        #expect(!pacer.isDue(at: .milliseconds(500)))
    }

    @Test func aFrameThatIsNotReadyIsAskedForAgainSoon() {
        commit(format: 1, frame: 3)
        #expect(read(512) == .pending)
        #expect(timeline.wakes == [USBVideoDevice.retry])
    }

    @Test func clearingTheHaltDropsThePayloadUnderWay() {
        commit(format: 1, frame: 3)
        source.state.withLock { $0.frame = Data(repeating: 1, count: 1000) }
        #expect(read(512) != .pending)
        control(0x02, 0x01, value: 0, index: 0x81)
        // The rest of the frame is gone; the next waits for its time.
        #expect(read(512) == .pending)
        // A halt set by the host stalls the endpoint until it is cleared.
        control(0x02, 0x03, value: 0, index: 0x81)
        #expect(read(512) == .stalled)
    }

    @Test func aResetOrAConfigurationEndsTheStream() {
        commit()
        device.reset()
        #expect(source.state.withLock { $0.stops } == 1)
        #expect(read(512) == .pending)
        commit()
        configure()
        #expect(source.state.withLock { $0.stops } == 2)
        #expect(read(512) == .pending)
    }

    // MARK: - Saved state

    @Test func restoresWhatItSavedAndTheStreamItCommitted() throws {
        commit(format: 2, frame: 1, interval: 666_666)
        let saved = try device.capture()
        let other = USBVideoDevice(source: source, serial: "SERIAL", now: { .zero }, after: { _, _ in })
        try other.restore(saved)
        #expect(try other.capture() == saved)
        #expect(source.state.withLock { $0.streams.count } == 2)
    }

    @Test func refusesAStateItCannotHave() throws {
        commit()
        guard case .camera(var saved) = try device.capture() else {
            Issue.record("not a camera's state")
            return
        }
        var damaged = saved
        damaged.committed = Self.proposal(format: 9, frame: 1, interval: 1).bytes
        #expect(throws: HypervisorError.self) { try device.restore(.camera(damaged)) }
        damaged = saved
        damaged.error = 0x03
        #expect(throws: HypervisorError.self) { try device.restore(.camera(damaged)) }
        saved.standard.configuration = 0
        #expect(throws: HypervisorError.self) { try device.restore(.camera(saved)) }
        #expect(throws: HypervisorError.self) { try device.restore(.stateless) }
    }
}

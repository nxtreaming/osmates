import Foundation
import OSMatesDomain

// What the camera device takes its frames from: the machine's camera, between it and the Mac (ADR-0198). The device
// calls these with the controller's lock held, so none waits.
protocol USBVideoSource: AnyObject, Sendable {
    // The guest committed `stream`; `reading` is false for a restore, whose guest has yet to read it.
    func streamStarted(_ stream: CameraStream, reading: Bool)
    // The device left the guest, or the guest reset it.
    func streamStopped()
    // The guest reads its stream: the newest frame for it, nil while none is ready.
    func frame() -> Data?
}

// "OSMates Camera", a USB Video Class 1.5 function that streams on one bulk IN endpoint (ADR-0198). Sections are UVC
// 1.5's (UVC) and USB 2.0's. @unchecked Sendable: `lock` guards the state.
final class USBVideoDevice: USBBuiltInDevice, @unchecked Sendable {
    static let endpoint: UInt8 = 0x81
    // UVC 2.4.3.3: a header of two bytes, bHeaderLength and bmHeaderInfo, without a time stamp.
    static let headerLength = 2
    // A wake for a frame that was not ready comes this much later.
    static let retry = Duration.milliseconds(5)
    private static let endpoints: Set<UInt8> = [endpoint]
    // The control interface has one alternate setting, and so has the streaming one, whose bulk endpoint is in it.
    private static var requests: USBStandardRequests { USBStandardRequests(alternateCounts: [1, 1]) }

    let speed = USBSpeed.high
    private let source: any USBVideoSource
    private let serial: String
    // The guest's counter, which stands still while the machine holds the guest.
    private let now: @Sendable () -> Duration
    private let after: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void
    private let lock = NSLock()
    private var state = State()
    private var wake: (@Sendable () -> Void)?
    // When the wake asked for comes, by the guest's counter; nil when none is asked for.
    private var wakeAt: Duration?

    private struct State {
        var standard = USBVideoDevice.requests
        var probe = UVCStreamControl.standard
        var committed: UVCStreamControl?
        var stream: UVCCommittedStream?
        var error = UVCRequestError.none
        // The frame ID bit of the payload under way, which each new frame toggles (UVC 2.4.3.3).
        var frameID = false
        var payload = Data()
        var sent = 0
        // A payload shorter than the largest ended exactly at the end of a transfer, so a zero-length packet ends it
        // (USB 2.0, 5.8.3).
        var endsWithZeroLength = false
        var pacer: FramePacer?
    }

    init(
        source: any USBVideoSource, serial: String, now: @escaping @Sendable () -> Duration,
        after: @escaping @Sendable (Duration, @escaping @Sendable () -> Void) -> Void
    ) {
        self.source = source
        self.serial = serial
        self.now = now
        self.after = after
    }

    // MARK: - Saved state (ADR-0064)

    // A payload under way is not kept: a restored stream starts with its next frame.
    struct SavedState: Codable, Equatable, Sendable {
        var standard: USBStandardRequests.SavedState
        var probe: Data
        var committed: Data?
        var error: UInt8
        var frameID: Bool
    }

    func capture() throws -> DeviceState {
        lock.withLock {
            .camera(
                SavedState(
                    standard: state.standard.saved, probe: state.probe.bytes, committed: state.committed?.bytes,
                    error: state.error.rawValue, frameID: state.frameID))
        }
    }

    // Each control as a SET_CUR could have left it: one the device negotiates to itself.
    func restore(_ saved: DeviceState) throws {
        let name = "the USB camera"
        guard case .camera(let saved) = saved else { throw DeviceState.mismatch(name, saved) }
        var restored = State()
        try restored.standard.restore(saved.standard, endpoints: Self.endpoints, device: name)
        func control(_ bytes: Data) throws -> UVCStreamControl {
            let control = UVCStreamControl(bytes)
            guard bytes.count == UVCStreamControl.length, case .success(let negotiated) = UVCFormats.negotiate(control),
                negotiated == control
            else { throw DeviceState.invalid(name, "has a stream control it cannot have") }
            return control
        }
        restored.probe = try control(saved.probe)
        restored.committed = try saved.committed.map(control)
        guard let error = UVCRequestError(rawValue: saved.error) else {
            throw DeviceState.invalid(name, "has a request error it cannot have")
        }
        guard restored.committed == nil || restored.standard.configuration == 1 else {
            throw DeviceState.invalid(name, "streams while it is not configured")
        }
        restored.error = error
        restored.frameID = saved.frameID
        restored.stream = restored.committed.flatMap(UVCFormats.stream)
        restored.pacer = restored.stream.map { FramePacer(interval: $0.interval) }
        let stream = restored.stream
        lock.withLock {
            state = restored
            wakeAt = nil
        }
        if let stream {
            source.streamStarted(stream.stream, reading: false)
        } else {
            source.streamStopped()
        }
    }

    func connect(wake: @escaping @Sendable () -> Void) {
        lock.withLock { self.wake = wake }
    }

    // A port reset, a controller reset or a plug: an unconfigured device without a stream.
    func reset() {
        lock.withLock {
            state = State()
            wakeAt = nil
        }
        source.streamStopped()
    }

    func stop() {
        lock.withLock {
            wake = nil
            wakeAt = nil
        }
        source.streamStopped()
    }

    // MARK: - Control requests

    // No more than the setup's wLength, as the other devices answer.
    func control(_ setup: USBSetup, data: Data) -> Data? {
        handle(setup, data: data).map { setup.isIn ? Data($0.prefix(Int(setup.length))) : Data() }
    }

    private enum Outcome {
        case reply(Data?)
        case started(Data, UVCCommittedStream)
        case stopped(Data)
    }

    private func handle(_ setup: USBSetup, data: Data) -> Data? {
        let outcome = lock.withLock { () -> Outcome in
            switch state.standard.handle(setup, endpoints: Self.endpoints) {
            case .data(let reply):
                // CLEAR_FEATURE(ENDPOINT_HALT) on the stream's endpoint, which Windows and Linux send as a bulk stream
                // stops, drops the payload under way with the data toggle; the commit stays.
                if setup.requestType == 0x02, setup.request == 0x01,
                    UInt8(truncatingIfNeeded: setup.index) == Self.endpoint
                {
                    endPayload()
                }
                // SET_CONFIGURATION ends the stream.
                if setup.requestType == 0x00, setup.request == 0x09 {
                    let streamed = state.stream != nil
                    endStream()
                    return streamed ? .stopped(reply) : .reply(reply)
                }
                return .reply(reply)
            case .stall:
                return .reply(nil)
            case .unhandled:
                break
            }
            if (setup.requestType, setup.request) == (0x80, 0x06) {
                let descriptor = UVCDescriptors.descriptor(
                    type: UInt8(setup.value >> 8), index: UInt8(setup.value & 0xFF), serial: serial)
                return .reply(descriptor.map { Data($0) })
            }
            return classRequest(setup, data: data)
        }
        switch outcome {
        case .reply(let reply):
            return reply
        case .started(let reply, let stream):
            source.streamStarted(stream.stream, reading: true)
            return reply
        case .stopped(let reply):
            source.streamStopped()
            return reply
        }
    }

    // UVC 4.2: requests to an interface, the entity in wIndex's high byte, the control selector in wValue's. Each sets
    // the Request Error Code Control, which a failed one leaves with its code as it stalls.
    private func classRequest(_ setup: USBSetup, data: Data) -> Outcome {
        guard setup.requestType == 0x21 || setup.requestType == 0xA1, setup.value & 0xFF == 0 else {
            return .reply(nil)
        }
        let interface = UInt8(setup.index & 0xFF)
        let entity = UInt8(setup.index >> 8)
        let selector = UInt8(setup.value >> 8)
        guard state.standard.configuration == 1 else { return fail(.wrongState) }
        switch (interface, entity) {
        case (UVCDescriptors.controlInterface, 0):
            // VC_REQUEST_ERROR_CODE_CONTROL, UVC 4.2.1.2: GET_CUR and GET_INFO only; reading it is a request too.
            guard selector == 0x02 else { return fail(.invalidControl) }
            switch setup.request {
            case 0x81:
                let code = state.error
                state.error = .none
                return .reply(Data([code.rawValue]))
            case 0x86:
                state.error = .none
                return .reply(Data([0x01]))
            default:
                return fail(.invalidRequest)
            }
        case (UVCDescriptors.controlInterface, UVCDescriptors.cameraTerminal),
            (UVCDescriptors.controlInterface, UVCDescriptors.outputTerminal):
            // Neither terminal has a control (bmControls 0).
            return fail(.invalidControl)
        case (UVCDescriptors.controlInterface, _):
            return fail(.invalidUnit)
        case (UVCDescriptors.streamingInterface, 0):
            return streamingRequest(setup, selector: selector, data: data)
        case (UVCDescriptors.streamingInterface, _):
            return fail(.invalidUnit)
        default:
            return fail(.invalidRequest)
        }
    }

    // VS_PROBE_CONTROL (1) and VS_COMMIT_CONTROL (2), UVC 4.3.1.1; the streaming interface has no other control.
    private func streamingRequest(_ setup: USBSetup, selector: UInt8, data: Data) -> Outcome {
        guard selector == 0x01 || selector == 0x02 else { return fail(.invalidControl) }
        let isProbe = selector == 0x01
        switch setup.request {
        // SET_CUR.
        case 0x01:
            guard UVCStreamControl.lengths.contains(data.count) else { return fail(.invalidRequest) }
            switch UVCFormats.negotiate(UVCStreamControl(data)) {
            case .failure(let error):
                return fail(error)
            case .success(let negotiated):
                state.error = .none
                guard !isProbe, let stream = UVCFormats.stream(of: negotiated) else {
                    state.probe = negotiated
                    return .reply(Data())
                }
                endPayload()
                state.committed = negotiated
                state.stream = stream
                state.pacer = FramePacer(interval: stream.interval)
                return .started(Data(), stream)
            }
        // GET_CUR, and for the probe GET_MIN, GET_MAX, GET_RES and GET_DEF.
        case 0x81:
            state.error = .none
            return .reply((isProbe ? state.probe : state.committed ?? state.probe).bytes)
        case 0x82 where isProbe, 0x83 where isProbe:
            state.error = .none
            return .reply(UVCFormats.bound(of: state.probe, longest: setup.request == 0x83).bytes)
        case 0x84 where isProbe:
            state.error = .none
            return .reply(UVCStreamControl().bytes)
        case 0x87 where isProbe:
            state.error = .none
            return .reply(UVCStreamControl.standard.bytes)
        // GET_LEN and GET_INFO: 48 bytes, GET and SET supported.
        case 0x85:
            state.error = .none
            return .reply(Data(USBDescriptor.le(UInt16(UVCStreamControl.length))))
        case 0x86:
            state.error = .none
            return .reply(Data([0x03]))
        default:
            return fail(.invalidRequest)
        }
    }

    private func fail(_ error: UVCRequestError) -> Outcome {
        state.error = error
        return .reply(nil)
    }

    // MARK: - The stream

    func transferIn(endpoint: Int, length: Int) -> USBTransfer {
        guard endpoint == Int(Self.endpoint & 0x0F) else { return .stalled }
        let time = now()
        enum Next {
            case transfer(USBTransfer)
            case frame
        }
        let next = lock.withLock { () -> Next in
            if state.standard.halted.contains(Self.endpoint) { return .transfer(.stalled) }
            // No stream: the device NAKs, as a camera that has nothing to send.
            guard let pacer = state.pacer, state.stream != nil else { return .transfer(.pending) }
            if let part = nextPart(length) { return .transfer(.completed(part)) }
            guard pacer.isDue(at: time) else {
                if let due = pacer.next { askWake(at: due, now: time) }
                return .transfer(.pending)
            }
            return .frame
        }
        guard case .frame = next else {
            if case .transfer(let transfer) = next { return transfer }
            return .pending
        }
        let frame = source.frame()
        return lock.withLock {
            guard let stream = state.stream, state.pacer != nil, state.payload.isEmpty else { return .pending }
            guard let frame, Self.fits(frame, stream) else {
                askWake(at: time + Self.retry, now: time)
                return .pending
            }
            state.pacer?.sent(at: time)
            state.frameID.toggle()
            // One payload a frame, so each carries its frame's end (UVC 2.4.3.3).
            state.payload = UVCPayloadHeader.make(frameID: state.frameID, endOfFrame: true) + frame
            state.sent = 0
            return nextPart(length).map { .completed($0) } ?? .pending
        }
    }

    // MJPEG's frames fit the size the guest's buffers take; YUY2's are exactly a frame's pixels.
    private static func fits(_ frame: Data, _ stream: UVCCommittedStream) -> Bool {
        switch stream.stream.format {
        case .mjpeg: !frame.isEmpty && frame.count <= stream.maxFrameSize
        case .yuy2: frame.count == stream.maxFrameSize
        }
    }

    func transferOut(endpoint: Int, data: Data) -> USBTransfer {
        .stalled
    }

    // With `lock` held: the next part of the payload under way, at most `length` bytes; nil when there is none.
    private func nextPart(_ length: Int) -> Data? {
        if state.endsWithZeroLength {
            state.endsWithZeroLength = false
            return Data()
        }
        guard !state.payload.isEmpty else { return nil }
        let count = min(length, state.payload.count - state.sent)
        let start = state.payload.startIndex + state.sent
        let part = state.payload.subdata(in: start..<start + count)
        state.sent += count
        if state.sent == state.payload.count {
            let largest = Int(state.committed?.maxPayloadTransferSize ?? 0)
            // A transfer the payload filled exactly ends it only at the largest payload, as hosts count it.
            state.endsWithZeroLength = count == length && state.payload.count < largest
            state.payload = Data()
            state.sent = 0
        }
        return part
    }

    private func endPayload() {
        state.payload = Data()
        state.sent = 0
        state.endsWithZeroLength = false
    }

    private func endStream() {
        endPayload()
        state.committed = nil
        state.stream = nil
        state.pacer = nil
        wakeAt = nil
    }

    // With `lock` held: a wake of the port at `due` by the guest's counter, unless one comes sooner.
    private func askWake(at due: Duration, now: Duration) {
        if let wakeAt, wakeAt <= due { return }
        wakeAt = due
        after(max(due - now, .zero)) { [weak self] in
            guard let self else { return }
            let wake = self.lock.withLock { () -> (@Sendable () -> Void)? in
                guard self.wakeAt == due else { return nil }
                self.wakeAt = nil
                return self.wake
            }
            wake?()
        }
    }
}

import AVFAudio
import CoreAudio
import Foundation
import OSMatesAudioRealtime
import OSMatesDomain

// The Mac's default input, made only while the guest records with the microphone on (ADR-0099). @unchecked Sendable:
// `lock` guards the ring and converter, one thread reads, and the engine changes on `queue` alone.
public final class CoreAudioInput: @unchecked Sendable {
    static let rate = 48_000.0

    private var ring: OpaquePointer
    private var deviceRate: Double
    private let engine = AVAudioEngine()
    private var node: AVAudioSinkNode
    private var converter: InputConverter
    private let queue = DispatchQueue(label: "com.osmates.audio.input", qos: .userInitiated)
    private let lock = NSLock()
    private let problem: @Sendable (String) -> Void
    private let calls: AudioEngineCalls
    private var observation: DefaultDevices.Observation?
    private var configurationChanges: (any NSObjectProtocol)?
    // Rings of earlier devices, freed with the input: a block may still read one as the engine stops.
    private var retired: [OpaquePointer] = []

    init(macOS: HostMacOS, problem: @escaping @Sendable (String) -> Void) throws {
        self.problem = problem
        let calls = AudioEngineCalls(macOS: macOS)
        self.calls = calls
        guard DefaultDevices.device(.input) != nil else {
            throw CoreAudioSoundError.unavailable("the Mac has no input device")
        }
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, let converter = InputConverter(from: format.sampleRate),
            let ring = OSMSampleRingCreate(UInt32(format.sampleRate), 1)
        else { throw CoreAudioSoundError.unavailable("the Mac's input has no format OSMates takes") }
        self.ring = ring
        deviceRate = format.sampleRate
        self.converter = converter
        node = OSMMakeSinkNode(ring, calls.takesRealtimeSafeNodes)
        // From here a throw runs `deinit`, which frees the ring.
        try queue.sync { try connect(format) }
        observation = DefaultDevices.observe(.input, on: queue) { [weak self] in self?.followDefaultDevice() }
        configurationChanges = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            queue.async { self.reconnect() }
        }
    }

    deinit {
        engine.stop()
        OSMSampleRingDestroy(ring)
        for ring in retired {
            OSMSampleRingDestroy(ring)
        }
    }

    // Converted frames ready, about.
    public func available() -> Int {
        let (ring, rate) = lock.withLock { (self.ring, deviceRate) }
        return Int(Double(OSMSampleRingCount(ring)) * Self.rate / rate)
    }

    public func read(_ frames: UnsafeMutableBufferPointer<Int16>) -> Int {
        let (ring, converter) = lock.withLock { (self.ring, self.converter) }
        return converter.convert(from: ring, into: frames)
    }

    public func device() -> String? {
        DefaultDevices.device(.input).flatMap(DefaultDevices.name(of:))
    }

    // OSMates' share is the ring, the I/O buffer and the converter; the device's is its latency, its stream's and its
    // safety offset.
    public func latency() -> SoundLatency? {
        guard let device = DefaultDevices.device(.input), let deviceLatency = DefaultDevices.latency(of: device, .input)
        else { return nil }
        let (ring, rate, converter) = lock.withLock { (self.ring, deviceRate, self.converter) }
        let buffer =
            calls.withAudioUnit(of: engine.inputNode) { unit -> UInt32 in
                var frames: UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                let status = AudioUnitGetProperty(
                    unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, &size)
                return status == noErr ? frames : 0
            } ?? 0
        let ours =
            DefaultDevices.duration(frames: Double(OSMSampleRingCount(ring)) + Double(buffer), rate: rate)
            + converter.delay
        return SoundLatency(osmates: Milliseconds(ours), device: Milliseconds(deviceLatency))
    }

    public func stop() {
        observation?.remove()
        observation = nil
        if let configurationChanges {
            NotificationCenter.default.removeObserver(configurationChanges)
        }
        configurationChanges = nil
        queue.sync {
            engine.stop()
            engine.detach(node)
        }
    }

    // On `queue`.
    private func connect(_ format: AVAudioFormat) throws {
        engine.attach(node)
        do {
            try calls.connect(engine.inputNode, to: node, format: format, in: engine)
            engine.prepare()
            try engine.start()
        } catch {
            throw CoreAudioSoundError.unavailable("the Mac's input did not start: \(error.localizedDescription)")
        }
    }

    private func followDefaultDevice() {
        guard let device = DefaultDevices.device(.input) else {
            engine.stop()
            problem("the Mac has no input device")
            return
        }
        do {
            try calls.setDevice(device, of: engine.inputNode)
        } catch {
            problem("the Mac's new input device cannot be used: \(error.localizedDescription)")
            return
        }
        reconnect()
    }

    // Another device or rate: a new ring and converter at the input's format.
    private func reconnect() {
        engine.stop()
        engine.detach(node)
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, let converter = InputConverter(from: format.sampleRate),
            let ring = OSMSampleRingCreate(UInt32(format.sampleRate), 1)
        else { return problem("the Mac's input has no format OSMates takes") }
        let node = OSMMakeSinkNode(ring, calls.takesRealtimeSafeNodes)
        lock.withLock {
            retired.append(self.ring)
            self.ring = ring
            deviceRate = format.sampleRate
            self.converter = converter
            self.node = node
        }
        do {
            try connect(format)
        } catch {
            problem(String(describing: error))
        }
    }
}

// From the input's rate, mono Float32, to 48 kHz 16-bit mono, as the guest's microphone has it.
final class InputConverter: @unchecked Sendable {
    // @unchecked Sendable: one thread converts at a time, the scheduler's.
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    // What the converter holds back.
    let delay: Duration

    init?(from rate: Double) {
        guard let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
            let target = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true),
            let converter = AVAudioConverter(from: source, to: target),
            let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 4096)
        else { return nil }
        self.converter = converter
        self.input = input
        delay = DefaultDevices.duration(frames: Double(converter.primeInfo.leadingFrames), rate: rate)
    }

    // Frames of 48 kHz from what the ring holds now, at most the buffer's size.
    func convert(from ring: OpaquePointer, into frames: UnsafeMutableBufferPointer<Int16>) -> Int {
        convert(into: frames) { capacity, samples in
            Int(OSMSampleRingRead(ring, samples, UInt32(capacity)))
        }
    }

    // `source` fills at most `capacity` samples and returns how many.
    func convert(into frames: UnsafeMutableBufferPointer<Int16>, source: (Int, UnsafeMutablePointer<Float>) -> Int)
        -> Int
    {
        guard !frames.isEmpty,
            let output = AVAudioPCMBuffer(
                pcmFormat: converter.outputFormat, frameCapacity: AVAudioFrameCount(frames.count)),
            let samples = input.floatChannelData?[0]
        else { return 0 }
        let input = input
        var error: NSError?
        let status = withoutActuallyEscaping(source) { source in
            converter.convert(to: output, error: &error) { count, outcome in
                let read = source(min(Int(count), Int(input.frameCapacity)), samples)
                guard read > 0 else {
                    outcome.pointee = .noDataNow
                    return nil
                }
                input.frameLength = AVAudioFrameCount(read)
                outcome.pointee = .haveData
                return input
            }
        }
        guard status != .error, let converted = output.int16ChannelData?[0] else { return 0 }
        let count = min(Int(output.frameLength), frames.count)
        for index in 0..<count {
            frames[index] = converted[index]
        }
        return count
    }
}

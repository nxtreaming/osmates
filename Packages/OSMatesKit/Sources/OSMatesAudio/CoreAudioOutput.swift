import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation
import OSMatesAudioRealtime
import OSMatesDomain

// A machine's sound on the Mac's default output, which it follows (ADR-0099). @unchecked Sendable: one producer fills
// the ring, the source node's block drains it, and the engine changes on `queue` alone.
public final class CoreAudioOutput: @unchecked Sendable {
    static let rate = 48_000.0
    // The I/O buffer OSMates asks of the device, in its frames.
    static let bufferFrames: UInt32 = 256

    private let ring: OpaquePointer
    private let engine = AVAudioEngine()
    private let node: AVAudioSourceNode
    private let format: AVAudioFormat
    private let queue = DispatchQueue(label: "com.osmates.audio.output", qos: .userInitiated)
    private let problem: @Sendable (String) -> Void
    private let calls: AudioEngineCalls
    private var scratch: [Float] = []
    private var observation: DefaultDevices.Observation?
    private var configurationChanges: (any NSObjectProtocol)?

    init(macOS: HostMacOS, problem: @escaping @Sendable (String) -> Void) throws {
        let calls = AudioEngineCalls(macOS: macOS)
        self.calls = calls
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 2),
            let ring = OSMSampleRingCreate(UInt32(Self.rate / 10), 2)
        else { throw CoreAudioSoundError.unavailable("the output's format cannot be made") }
        self.format = format
        self.ring = ring
        self.problem = problem
        node = OSMMakeSourceNode(format, ring, calls.takesRealtimeSafeNodes)
        // From here a throw runs `deinit`, which frees the ring.
        guard DefaultDevices.device(.output) != nil else {
            throw CoreAudioSoundError.unavailable("the Mac has no output device")
        }
        try queue.sync {
            engine.attach(node)
            try calls.connect(node, to: engine.mainMixerNode, format: format, in: engine)
            try startEngine()
        }
        observation = DefaultDevices.observe(.output, on: queue) { [weak self] in self?.followDefaultDevice() }
        configurationChanges = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            queue.async { self.restart() }
        }
    }

    // The node's block reads the ring until the engine stops.
    deinit {
        engine.stop()
        OSMSampleRingDestroy(ring)
    }

    // Interleaved 16-bit stereo, converted as it goes into the ring; what does not fit is dropped.
    public func write(_ frames: UnsafeBufferPointer<Int16>) {
        if scratch.count < frames.count {
            scratch = [Float](repeating: 0, count: frames.count)
        }
        scratch.withUnsafeMutableBufferPointer { floats in
            guard let base = floats.baseAddress else { return }
            Self.convert(frames, into: floats)
            _ = OSMSampleRingWrite(ring, base, UInt32(frames.count / 2))
        }
    }

    // Exact: every 16-bit value has its Float32 at 1/32768 a step.
    static func convert(_ samples: UnsafeBufferPointer<Int16>, into floats: UnsafeMutableBufferPointer<Float>) {
        for index in 0..<min(samples.count, floats.count) {
            floats[index] = Float(samples[index]) / 32768
        }
    }

    public func buffered() -> Int {
        Int(OSMSampleRingCount(ring))
    }

    public func underruns() -> Int {
        Int(OSMSampleRingUnderruns(ring))
    }

    public func device() -> String? {
        DefaultDevices.device(.output).flatMap(DefaultDevices.name(of:))
    }

    // OSMates' share is the ring and the I/O buffer; the device's is its latency, its stream's and its safety offset.
    public func latency() -> SoundLatency? {
        guard let device = DefaultDevices.device(.output), let rate = DefaultDevices.sampleRate(of: device),
            let deviceLatency = DefaultDevices.latency(of: device, .output)
        else { return nil }
        let ours =
            DefaultDevices.duration(frames: Double(buffered()), rate: Self.rate)
            + DefaultDevices.duration(frames: Double(Self.bufferFrames), rate: rate)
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
    private func startEngine() throws {
        calls.withAudioUnit(of: engine.outputNode) { unit in
            var frames = Self.bufferFrames
            AudioUnitSetProperty(
                unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames,
                UInt32(MemoryLayout<UInt32>.size))
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw CoreAudioSoundError.unavailable("the Mac's output did not start: \(error.localizedDescription)")
        }
    }

    private func followDefaultDevice() {
        guard let device = DefaultDevices.device(.output) else {
            engine.stop()
            problem("the Mac has no output device")
            return
        }
        do {
            try calls.setDevice(device, of: engine.outputNode)
        } catch {
            problem("the Mac's new output device cannot be used: \(error.localizedDescription)")
            return
        }
        restart()
    }

    // The engine stopped for a change of the device's rate or channels; the ring carries on.
    private func restart() {
        engine.stop()
        do {
            try calls.connect(node, to: engine.mainMixerNode, format: format, in: engine)
            try startEngine()
        } catch {
            problem(String(describing: error))
        }
    }
}

public enum CoreAudioSoundError: Error, CustomStringConvertible, Equatable {
    case unavailable(String)

    public var description: String {
        switch self {
        case .unavailable(let reason): reason
        }
    }
}

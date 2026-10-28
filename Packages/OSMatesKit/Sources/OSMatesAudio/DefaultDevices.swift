import CoreAudio
import Foundation

// The Mac's default devices and what Core Audio tells of them.
enum DefaultDevices {
    enum Direction {
        case output, input

        var defaultDevice: AudioObjectPropertySelector {
            self == .output ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultInputDevice
        }

        var scope: AudioObjectPropertyScope {
            self == .output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput
        }
    }

    static func device(_ direction: Direction) -> AudioObjectID? {
        let device: AudioObjectID? = read(
            AudioObjectID(kAudioObjectSystemObject), direction.defaultDevice, kAudioObjectPropertyScopeGlobal)
        return device.flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    static func name(of device: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    static func sampleRate(of device: AudioObjectID) -> Double? {
        read(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal)
    }

    // The device's own delay: its latency, its first stream's and its safety offset.
    static func latency(of device: AudioObjectID, _ direction: Direction) -> Duration? {
        guard let rate = sampleRate(of: device), rate > 0 else { return nil }
        let deviceLatency: UInt32 = read(device, kAudioDevicePropertyLatency, direction.scope) ?? 0
        let safetyOffset: UInt32 = read(device, kAudioDevicePropertySafetyOffset, direction.scope) ?? 0
        var streamLatency: UInt32 = 0
        if let stream: AudioObjectID = read(device, kAudioDevicePropertyStreams, direction.scope) {
            streamLatency = read(stream, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) ?? 0
        }
        return duration(frames: Double(deviceLatency + safetyOffset + streamLatency), rate: rate)
    }

    static func duration(frames: Double, rate: Double) -> Duration {
        .microseconds(Int64((frames / rate * 1_000_000).rounded()))
    }

    // Calls `change` on `queue` when the default device of that direction changes, until the token's removal.
    static func observe(_ direction: Direction, on queue: DispatchQueue, change: @escaping @Sendable () -> Void)
        -> Observation
    {
        var address = AudioObjectPropertyAddress(
            mSelector: direction.defaultDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in change() }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        return Observation(address: address, queue: queue, block: block)
    }

    struct Observation {
        var address: AudioObjectPropertyAddress
        var queue: DispatchQueue
        var block: AudioObjectPropertyListenerBlock

        func remove() {
            var address = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        }
    }

    private static func read<Value>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope
    ) -> Value? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<Value>.size)
        let pointer = UnsafeMutableRawPointer.allocate(
            byteCount: MemoryLayout<Value>.size, alignment: MemoryLayout<Value>.alignment)
        defer { pointer.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer) == noErr,
            size == MemoryLayout<Value>.size
        else { return nil }
        return pointer.load(as: Value.self)
    }
}

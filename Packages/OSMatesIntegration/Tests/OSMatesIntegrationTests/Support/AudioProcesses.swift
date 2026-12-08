import CoreAudio
import Foundation
import OSMatesTesting

// Core Audio's process objects, which say without TCC whether a process runs input or output and on which devices.
// Virtualization.framework runs every machine's sound in its own service, which no public API ties to one machine,
// so a test reads it with one guest running (ADR-0144).
enum AudioProcesses {
    struct Process: Hashable, Sendable, CustomStringConvertible {
        var processIdentifier: pid_t
        var bundleIdentifier: String?
        var runsOutput: Bool
        var runsInput: Bool
        var outputDevices: [AudioObjectID]
        var inputDevices: [AudioObjectID]

        var description: String {
            "pid \(processIdentifier) \(bundleIdentifier ?? "-") output \(runsOutput) on \(outputDevices), input "
                + "\(runsInput) on \(inputDevices)"
        }
    }

    static func all() -> [Process] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        return objects(system, kAudioHardwarePropertyProcessObjectList).map { object in
            Process(
                processIdentifier: value(object, kAudioProcessPropertyPID, pid_t(0)) ?? 0,
                bundleIdentifier: string(object, kAudioProcessPropertyBundleID),
                runsOutput: (value(object, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0) != 0,
                runsInput: (value(object, kAudioProcessPropertyIsRunningInput, UInt32(0)) ?? 0) != 0,
                outputDevices: objects(object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput),
                inputDevices: objects(object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput))
        }
    }

    // The framework's service has a process object from a start whose output has a sink, and none for a muted run.
    static func framework() -> [Process] {
        all().filter { $0.bundleIdentifier == PrivacyLog.frameworkService }
    }

    static var defaultOutput: AudioObjectID? {
        value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
            .flatMap { $0 == kAudioObjectUnknown ? nil : $0 }
    }

    static func frameworkPlays(onDefaultOutput: Bool = true) -> Bool {
        let output = defaultOutput
        return framework().contains {
            $0.runsOutput && (!onDefaultOutput || $0.outputDevices.contains { $0 == output })
        }
    }

    static func frameworkRecords() -> Bool {
        framework().contains(where: \.runsInput)
    }

    private static func value<Value>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ empty: Value,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> Value? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value = empty
        var size = UInt32(MemoryLayout<Value>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var text: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &text) == noErr, let text else { return nil }
        return text.takeRetainedValue() as String
    }

    private static func objects(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &list) == noErr else { return [] }
        return Array(list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
}

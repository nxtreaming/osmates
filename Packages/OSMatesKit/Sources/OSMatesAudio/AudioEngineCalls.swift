import AVFAudio
import AudioToolbox
import CoreAudio
import OSMatesDomain

// AVAudioEngine's calls of macOS 27, or before it the ones 27 deprecates and keeps, which a Mac on 27 also runs
// (ADR-0221).
struct AudioEngineCalls: Sendable {
    let macOS: HostMacOS

    // The source and sink nodes' realtime-safe initializers, which OSMatesAudioRealtime checks with `@available`.
    var takesRealtimeSafeNodes: Bool { macOS.has(.audioUnitAccess) }

    func connect(_ source: AVAudioNode, to destination: AVAudioNode, format: AVAudioFormat, in engine: AVAudioEngine)
        throws
    {
        if macOS.has(.audioUnitAccess), #available(macOS 27.0, *) {
            try engine.connectNode(source, to: destination, format: format)
        } else {
            engine.connect(source, to: destination, format: format)
        }
    }

    // Nil when the node has no unit.
    func withAudioUnit<Result>(of node: AVAudioIONode, _ body: (AudioUnit) -> Result) -> Result? {
        if macOS.has(.audioUnitAccess), #available(macOS 27.0, *) {
            return node.withAudioUnit { unit -> Result? in
                guard let unit = copy unit else { return nil }
                return body(unit)
            }
        }
        return node.audioUnit.map(body)
    }

    func setDevice(_ device: AudioDeviceID, of node: AVAudioIONode) throws {
        if macOS.has(.audioUnitAccess), #available(macOS 27.0, *) {
            try node.withAUAudioUnit { unit in try unit.setDeviceID(device) }
        } else {
            try node.auAudioUnit.setDeviceID(device)
        }
    }
}

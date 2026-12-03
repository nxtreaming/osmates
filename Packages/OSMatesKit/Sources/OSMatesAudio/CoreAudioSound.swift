import AVFAudio
import Foundation
import OSMatesDomain

// The Mac's side of an engine machine's sound and macOS's microphone permission for this process (ADR-0099).
public struct CoreAudioSound: Sendable {
    private let macOS: HostMacOS

    // `macOS` picks AVAudioEngine's calls (ADR-0221).
    public init(macOS: HostMacOS) {
        self.macOS = macOS
    }

    // Read without opening it, which a Virtualization machine's input stream records (ADR-0144).
    public static var hasDefaultInput: Bool {
        DefaultDevices.device(.input) != nil
    }

    public func startOutput(problem: @escaping @Sendable (String) -> Void) throws -> CoreAudioOutput {
        try CoreAudioOutput(macOS: macOS, problem: problem)
    }

    // Opens the Mac's input, so only with macOS's yes: without one, macOS would ask.
    public func startInput(problem: @escaping @Sendable (String) -> Void) throws -> CoreAudioInput {
        guard microphoneAccess() == .granted else {
            throw CoreAudioSoundError.unavailable("macOS has not allowed OSMates the microphone")
        }
        return try CoreAudioInput(macOS: macOS, problem: problem)
    }

    // Read without asking.
    public func microphoneAccess() -> MicrophoneAccess {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .denied: .denied
        default: .undetermined
        }
    }

    public func requestMicrophoneAccess(_ answer: @escaping @Sendable (Bool) -> Void) {
        AVAudioApplication.requestRecordPermission(completionHandler: answer)
    }
}

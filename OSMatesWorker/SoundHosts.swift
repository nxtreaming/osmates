import Foundation
import OSMatesAudio
import OSMatesDomain
import OSMatesHypervisor
import OSMatesPlatform
import OSMatesVirtualization
import os

// The Mac's sound devices for this worker's engine machine (ADR-0099): Core Audio, or in a Debug build the files that
// the `TestSound` default names for the machine, read at each stream's start as `TestSerialPortIDs` is. A
// Virtualization machine's device plays and records in the framework's own process, so its host is only read
// (ADR-0144).
nonisolated enum SoundHosts {
    static func framework() -> VirtualizationEngine.FrameworkSoundHost {
        let coreAudio = CoreAudioSound(macOS: SystemHostFacts.macOS)
        return VirtualizationEngine.FrameworkSoundHost(
            hasInput: { CoreAudioSound.hasDefaultInput }, microphoneAccess: { coreAudio.microphoneAccess() })
    }

    static func make(machine: VirtualMachineID, logger: Logger) -> HypervisorEngine.SoundHost {
        let coreAudio = CoreAudioSound(macOS: SystemHostFacts.macOS)
        return HypervisorEngine.SoundHost(
            startOutput: { problem in
                #if DEBUG
                    if let files = testSound(of: machine, logger: logger) { return output(try files.startOutput()) }
                #endif
                return output(try coreAudio.startOutput(problem: problem))
            },
            startInput: { problem in
                #if DEBUG
                    if let files = testSound(of: machine, logger: logger) { return input(try files.startInput()) }
                #endif
                return input(try coreAudio.startInput(problem: problem))
            },
            microphoneAccess: {
                #if DEBUG
                    if testSound(of: machine, logger: nil) != nil { return .granted }
                #endif
                return coreAudio.microphoneAccess()
            },
            requestMicrophoneAccess: { answer in coreAudio.requestMicrophoneAccess(answer) })
    }

    private static func output(_ output: CoreAudioOutput) -> HypervisorEngine.SoundHost.Output {
        HypervisorEngine.SoundHost.Output(
            write: { output.write($0) }, buffered: { output.buffered() }, isPaced: true, device: { output.device() },
            latency: { output.latency() }, underruns: { output.underruns() }, stop: { output.stop() })
    }

    private static func input(_ input: CoreAudioInput) -> HypervisorEngine.SoundHost.Input {
        HypervisorEngine.SoundHost.Input(
            available: { input.available() }, read: { input.read($0) }, isPaced: true, device: { input.device() },
            latency: { input.latency() }, stop: { input.stop() })
    }

    #if DEBUG
        // Named in `vm info`, so that a test tells an open file stream from a closed one.
        private static let filesDevice = "TestSound files"

        private static func output(_ output: FileSoundOutput) -> HypervisorEngine.SoundHost.Output {
            HypervisorEngine.SoundHost.Output(
                write: { output.write($0) }, buffered: { 0 }, isPaced: false, device: { filesDevice }, latency: { nil },
                underruns: { 0 }, stop: { output.stop() })
        }

        private static func input(_ input: FileSoundInput) -> HypervisorEngine.SoundHost.Input {
            HypervisorEngine.SoundHost.Input(
                available: { .max }, read: { input.read($0) }, isPaced: false, device: { filesDevice },
                latency: { nil }, stop: {})
        }

        private static func testSound(of machine: VirtualMachineID, logger: Logger?) -> FileSound? {
            let folders = UserDefaults.standard.dictionary(forKey: "TestSound")
            guard let path = folders?[machine.description] as? String else { return nil }
            logger?.notice("The machine's sound goes to the test files in \(path, privacy: .public)")
            return FileSound(folder: URL(filePath: path, directoryHint: .isDirectory))
        }
    #endif
}

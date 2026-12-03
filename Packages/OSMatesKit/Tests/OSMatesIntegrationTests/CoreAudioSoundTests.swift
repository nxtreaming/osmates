import AVFAudio
import CoreAudio
import Foundation
import OSMatesAudio
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0099: the Mac's side of a machine's sound on this Mac's own devices. It plays silence, and records only where
// macOS already allows this process the microphone: it never asks.
extension IntegrationTests {
    @Suite(.serialized) struct CoreAudioSound {
        static var hasOutput: Bool { device(kAudioHardwarePropertyDefaultOutputDevice) }
        static var hasInput: Bool { OSMatesAudio.CoreAudioSound.hasDefaultInput }
        static var mayRecord: Bool { AVAudioApplication.shared.recordPermission == .granted }

        static func device(_ selector: AudioObjectPropertySelector) -> Bool {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var device = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
            return status == noErr && device != kAudioObjectUnknown
        }

        // AVAudioEngine's calls of macOS 27 and those before it, which macOS 27 keeps, so both run here (ADR-0221).
        static let macOSes = [HostMacOS.floor, HostMacOS.everyFeature]

        // A second of zeros goes out, the latency splits into OSMates' share and the device's, and macOS is asked for
        // no microphone.
        @Test(.timeLimit(.minutes(1)), .enabled(if: hasOutput, "this Mac has no default output"), arguments: macOSes)
        func playsOnTheDefaultOutput(macOS: HostMacOS) async throws {
            let started = Date.now
            let output = try OSMatesAudio.CoreAudioSound(macOS: macOS).startOutput { problem in
                Issue.record("\(problem)")
            }
            defer { output.stop() }
            let silence = [Int16](repeating: 0, count: 960)
            for _ in 0..<100 {
                silence.withUnsafeBufferPointer { output.write($0) }
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(output.buffered() < 480, "the Mac took the frames: \(output.buffered()) left")
            let latency = try #require(output.latency())
            print("Output on \(output.device() ?? "?"): OSMates \(latency.osmates), the device \(latency.device)")
            #expect(latency.osmates <= .milliseconds(25))
            #expect(output.device() != nil)
            let log = try IntegrationEnvironment.run(
                URL(filePath: "/usr/bin/log"), PrivacyLog.showArguments(since: started))
            let process = ProcessInfo.processInfo.processName
            #expect(
                PrivacyLog.requests(in: log, by: [process], for: ["kTCCServiceMicrophone"], preflights: false).isEmpty)
        }

        // 3 s from the Mac's input: 48000 converted frames a second, give or take 1 percent.
        @Test(
            .timeLimit(.minutes(1)),
            .enabled(if: hasInput && mayRecord, "macOS has not allowed this process the microphone, or no input"),
            arguments: macOSes)
        func recordsFromTheDefaultInput(macOS: HostMacOS) async throws {
            let input = try OSMatesAudio.CoreAudioSound(macOS: macOS).startInput { problem in
                Issue.record("\(problem)")
            }
            defer { input.stop() }
            var buffer = [Int16](repeating: 0, count: 9600)
            func read() -> Int { buffer.withUnsafeMutableBufferPointer { input.read($0) } }
            try await Task.sleep(for: .milliseconds(200))
            while read() > 0 {}
            var frames = 0
            let counting = ContinuousClock.now
            while ContinuousClock.now - counting < .seconds(3) {
                try await Task.sleep(for: .milliseconds(10))
                frames += read()
            }
            let seconds = Double((ContinuousClock.now - counting) / .milliseconds(1)) / 1000
            let rate = Double(frames) / seconds
            print("Input from \(input.device() ?? "?") at \(rate) frames a second")
            #expect(abs(rate - 48_000) <= 480, "\(rate)")
            #expect(input.latency() != nil)
        }
    }
}

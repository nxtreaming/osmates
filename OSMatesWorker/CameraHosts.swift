import CoreVideo
import Foundation
import OSMatesDomain
import OSMatesHypervisor
import OSMatesVideo
import os

// The Mac's cameras for this worker's engine machine (ADR-0198): AVFoundation, or in a Debug build a test pattern that
// the `TestCamera` default names for the machine, read at each capture's start as `TestSound` is, without asking macOS.
nonisolated enum CameraHosts {
    static func make(machine: VirtualMachineID, logger: Logger) -> HypervisorEngine.CameraHost {
        HypervisorEngine.CameraHost(
            start: { device, stream, ended in
                #if DEBUG
                    if usesTestPattern(machine, logger: logger) { return try pattern(stream) }
                #endif
                let camera = try AVFoundationCamera.start(device: device, stream: stream, ended: ended)
                return HypervisorEngine.CameraHost.Capture(
                    newest: { camera.newest }, device: camera.name, stop: { camera.stop() })
            },
            blank: { stream in
                let converter = try? CameraFrameConverter(stream: stream)
                defer { converter?.invalidate() }
                return converter?.blank()
            },
            access: {
                #if DEBUG
                    if usesTestPattern(machine, logger: nil) { return .granted }
                #endif
                return AVFoundationCamera.access()
            },
            requestAccess: { answer in AVFoundationCamera.requestAccess(answer) })
    }

    #if DEBUG
        // Named in `vm info`, so that a test tells the pattern from a camera.
        private static let patternDevice = "TestCamera pattern"

        private static func usesTestPattern(_ machine: VirtualMachineID, logger: Logger?) -> Bool {
            let machines = UserDefaults.standard.stringArray(forKey: "TestCamera") ?? []
            guard machines.contains(machine.description) else { return false }
            logger?.notice("The machine's camera shows the test pattern")
            return true
        }

        // White on the left half, black on the right, in the stream's format, which a guest's capture can check.
        private static func pattern(_ stream: CameraStream) throws -> HypervisorEngine.CameraHost.Capture {
            let converter = try CameraFrameConverter(stream: stream)
            let frame = CameraTestPattern.halves(width: stream.width, height: stream.height).flatMap(converter.convert)
            converter.invalidate()
            return HypervisorEngine.CameraHost.Capture(newest: { frame }, device: patternDevice, stop: {})
        }
    #endif
}

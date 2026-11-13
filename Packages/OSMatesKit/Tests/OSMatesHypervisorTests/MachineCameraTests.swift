import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

@Suite struct MachineCameraTests {
    // A Mac whose camera, answer and frames the test decides.
    final class ScriptedCameras: Sendable {
        struct State {
            var access = CameraAccess.granted
            var asked = 0
            var answer: (@Sendable (Bool) -> Void)?
            var starts: [(device: String?, stream: CameraStream)] = []
            var stops = 0
            var refuses = false
            var ended: (@Sendable (String) -> Void)?
            var frame = Data([0xFF, 0xD8, 0xFF, 0xD9])
        }

        let state = Mutex(State())

        var host: HypervisorEngine.CameraHost {
            HypervisorEngine.CameraHost(
                start: { device, stream, ended in
                    try self.state.withLock { state in
                        guard !state.refuses else { throw HypervisorError.unsupported("a camera that does not start") }
                        state.starts.append((device, stream))
                        state.ended = ended
                    }
                    return HypervisorEngine.CameraHost.Capture(
                        newest: { self.state.withLock { $0.frame } }, device: "FaceTime HD Camera",
                        stop: { self.state.withLock { $0.stops += 1 } })
                },
                blank: { stream in Data("black \(stream.width)".utf8) },
                access: { self.state.withLock { $0.access } },
                requestAccess: { answer in
                    self.state.withLock { state in
                        state.asked += 1
                        state.answer = answer
                    }
                })
        }

        // macOS's answer, as the person gives it.
        func answer(_ granted: Bool) {
            let answer = state.withLock { state in
                state.access = granted ? .granted : .denied
                return state.answer
            }
            answer?(granted)
        }

        var running: Bool {
            state.withLock { $0.starts.count > $0.stops }
        }
    }

    final class Clock: Sendable {
        let now = Mutex(Duration.seconds(1000))
        func advance(_ duration: Duration) { now.withLock { $0 += duration } }
    }

    final class Reports: Sendable {
        let events = Mutex<[MachineEvent]>([])

        var states: [CameraState] {
            let states = events.withLock {
                $0.compactMap { if case .camera(let report) = $0 { report.state } else { nil } }
            }
            return states.enumerated().filter { $0.offset == 0 || states[$0.offset - 1] != $0.element }.map(\.element)
        }
    }

    let cameras = ScriptedCameras()
    let clock = Clock()
    let reports = Reports()
    static let stream = CameraStream(format: .mjpeg, width: 1280, height: 720, framesPerSecond: 30)
    static let black = Data("black 1280".utf8)

    func camera(_ settings: CameraSettings, host: Bool = true) -> MachineCamera {
        let clock = clock
        let reports = reports
        let camera = MachineCamera(
            settings: settings, host: host ? cameras.host : nil,
            report: { event in
                reports.events.withLock { $0.append(event) }
            }, now: { clock.now.withLock { $0 } }, perform: { $0() })
        camera.announce()
        return camera
    }

    @Test func streamsTheChosenCameraOnceMacOSAllowsIt() {
        let camera = camera(CameraSettings(on: true, device: "FaceTime HD Camera"))
        camera.streamStarted(Self.stream, reading: true)
        #expect(cameras.state.withLock { $0.starts.map { $0.device } } == ["FaceTime HD Camera"])
        #expect(cameras.state.withLock { $0.starts.map { $0.stream } } == [Self.stream])
        #expect(camera.frame() == Data([0xFF, 0xD8, 0xFF, 0xD9]))
        let status = camera.status()
        #expect(status.state == .live && status.device == "FaceTime HD Camera" && status.frames == 1)
        #expect(status.stream == Self.stream)
        #expect(reports.states == [.idle, .live])
    }

    @Test func asksMacOSOnceAndGivesBlackFramesMeanwhile() {
        cameras.state.withLock { $0.access = .undetermined }
        let camera = camera(.off)
        camera.set(CameraSettings(on: true))
        #expect(cameras.state.withLock { $0.asked } == 1)
        #expect(camera.status().state == .asking)
        camera.streamStarted(Self.stream, reading: true)
        #expect(camera.frame() == Self.black)
        #expect(!cameras.running)
        cameras.answer(true)
        #expect(cameras.running)
        #expect(camera.frame() == Data([0xFF, 0xD8, 0xFF, 0xD9]))
        // Off and on again asks no more.
        camera.set(.off)
        camera.set(CameraSettings(on: true))
        #expect(cameras.state.withLock { $0.asked } == 1)
    }

    @Test func aRefusalKeepsTheMacsCameraOff() {
        cameras.state.withLock { $0.access = .undetermined }
        let camera = camera(.off)
        camera.set(CameraSettings(on: true))
        cameras.answer(false)
        camera.streamStarted(Self.stream, reading: true)
        for _ in 0..<5 {
            #expect(camera.frame() == Self.black)
            clock.advance(.milliseconds(500))
            camera.check()
        }
        #expect(cameras.state.withLock { $0.starts.isEmpty })
        let status = camera.status()
        #expect(status.state == .denied && status.access == .denied && status.device == nil)
        #expect(reports.states == [.off, .asking, .denied])
    }

    @Test func aMacThatSaidNoIsNeverAsked() {
        cameras.state.withLock { $0.access = .denied }
        let camera = camera(CameraSettings(on: true))
        camera.streamStarted(Self.stream, reading: true)
        #expect(camera.frame() == Self.black)
        #expect(cameras.state.withLock { $0.asked } == 0)
        #expect(camera.status().state == .denied)
    }

    @Test func anAgentsLeaseHoldsTheMacsCamera() {
        let camera = camera(CameraSettings(on: true))
        camera.streamStarted(Self.stream, reading: true)
        #expect(cameras.running)
        camera.setAgentDrives(true)
        #expect(!cameras.running)
        #expect(camera.frame() == Self.black)
        #expect(camera.status().state == .heldForAgent)
        camera.setAgentDrives(false)
        _ = camera.frame()
        #expect(cameras.running)
        #expect(reports.states == [.idle, .live, .heldForAgent, .live])
    }

    @Test func aLeaseNeverAsksMacOS() {
        cameras.state.withLock { $0.access = .undetermined }
        let camera = camera(CameraSettings(on: true))
        camera.setAgentDrives(true)
        camera.streamStarted(Self.stream, reading: true)
        _ = camera.frame()
        #expect(cameras.state.withLock { $0.asked } == 0)
    }

    @Test func theMacsCameraStopsWhenTheGuestStopsReading() {
        let camera = camera(CameraSettings(on: true))
        camera.streamStarted(Self.stream, reading: true)
        #expect(cameras.running)
        clock.advance(.milliseconds(1900))
        camera.check()
        #expect(cameras.running)
        clock.advance(.milliseconds(200))
        camera.check()
        #expect(!cameras.running)
        #expect(camera.status().state == .idle)
        // Reading again starts it again.
        _ = camera.frame()
        #expect(cameras.running)
        camera.streamStopped()
        #expect(!cameras.running)
    }

    @Test func aNewStreamOrCameraStartsTheMacsCameraAfresh() {
        let camera = camera(CameraSettings(on: true))
        camera.streamStarted(Self.stream, reading: true)
        let small = CameraStream(format: .yuy2, width: 640, height: 480, framesPerSecond: 15)
        camera.streamStarted(small, reading: true)
        #expect(cameras.state.withLock { $0.starts.map { $0.stream } } == [Self.stream, small])
        camera.set(CameraSettings(on: true, device: "Desk View Camera"))
        _ = camera.frame()
        #expect(cameras.state.withLock { $0.starts.last?.device } == "Desk View Camera")
        #expect(cameras.state.withLock { $0.stops } == 2)
    }

    @Test func aCameraThatDoesNotStartIsTriedAgainWhileTheGuestStreams() {
        cameras.state.withLock { $0.refuses = true }
        let camera = camera(CameraSettings(on: true))
        camera.streamStarted(Self.stream, reading: true)
        #expect(camera.status().state == .unavailable)
        #expect(camera.frame() == Self.black)
        cameras.state.withLock { $0.refuses = false }
        clock.advance(.milliseconds(500))
        camera.check()
        #expect(!cameras.running)
        clock.advance(.milliseconds(600))
        _ = camera.frame()
        #expect(cameras.running)
        #expect(camera.status().state == .live)
    }

    @Test func aCameraThatWentAwayIsTriedAgain() {
        let camera = camera(CameraSettings(on: true))
        camera.streamStarted(Self.stream, reading: true)
        cameras.state.withLock { $0.ended }?("the camera was disconnected")
        #expect(!cameras.running)
        #expect(camera.status().state == .unavailable)
        clock.advance(.milliseconds(1100))
        _ = camera.frame()
        #expect(cameras.running)
    }

    @Test func withoutAHostTheGuestGetsBlackYUY2() {
        let camera = camera(CameraSettings(on: true), host: false)
        let small = CameraStream(format: .yuy2, width: 4, height: 2, framesPerSecond: 30)
        camera.streamStarted(small, reading: true)
        #expect(camera.frame() == Data([16, 128, 16, 128, 16, 128, 16, 128, 16, 128, 16, 128, 16, 128, 16, 128]))
        #expect(camera.status().state == .unavailable && camera.status().access == nil)
    }

    @Test func theMachinesEndStopsTheMacsCamera() {
        let camera = camera(CameraSettings(on: true))
        camera.streamStarted(Self.stream, reading: true)
        camera.stop()
        #expect(!cameras.running)
    }
}

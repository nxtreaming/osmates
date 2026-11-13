import Foundation
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesHypervisor

// OSMates Camera as a guest's driver drives it: standard requests, UVC's class requests to every entity with every
// length, probe and commit, reads of the bulk stream of any length, halts; and between them the person's settings,
// macOS's answers, the Mac's frames, a camera that goes away, both clocks and a save, through a scripted Mac
// (ADR-0198).
enum USBVideoFuzz {
    enum HostOperation: Int, CaseIterable {
        case read, settings, agent, answer, frame, refuse, lose, time, wake, check, status, save
    }

    static let target = FuzzTarget(
        name: "usb-video", maximumSize: 4096,
        words: [0, 1, 2, 26, 34, 48, 512, 333_333, 666_666, 1_000_000, 2_000_000, 0x0100, 0x0200, 0x0150],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let cameras = MachineCameraTests.ScriptedCameras()
        cameras.state.withLock { $0.access = input.flag() ? .granted : .undetermined }
        let clock = MachineCameraTests.Clock()
        let guest = USBVideoDeviceTests.Timeline()
        let camera = MachineCamera(
            settings: CameraSettings(on: input.flag()), host: cameras.host, report: { _ in },
            now: { clock.now.withLock { $0 } }, perform: { $0() })
        let device = USBVideoDevice(
            source: camera, serial: "SERIAL", now: { guest.now }, after: { guest.after($0, $1) })
        device.connect {}
        camera.announce()
        USBDeviceFuzz.run(device, &input) { input in
            step(device, camera, cameras, clock, guest, &input)
        }
        camera.stop()
    }

    private static func step(
        _ device: USBVideoDevice, _ camera: MachineCamera, _ cameras: MachineCameraTests.ScriptedCameras,
        _ clock: MachineCameraTests.Clock, _ guest: USBVideoDeviceTests.Timeline, _ input: inout FuzzInput
    ) {
        switch HostOperation.allCases[input.choice(HostOperation.allCases.count)] {
        case .read:
            let length = Int(input.integer(UInt32.self) % (4 << 20))
            if case .completed(let data) = device.transferIn(endpoint: 1, length: length), data.count > length {
                fatalError("usb-video: a payload part longer than asked")
            }
        case .settings:
            let devices: [String?] = [nil, "FaceTime HD Camera", "Desk View Camera"]
            camera.set(CameraSettings(on: input.flag(), device: devices[input.choice(devices.count)]))
        case .agent:
            camera.setAgentDrives(input.flag())
        case .answer:
            cameras.answer(input.flag())
        case .frame:
            let frame = Data(input.bytes(upTo: 1024))
            cameras.state.withLock { $0.frame = frame }
        case .refuse:
            let refuses = input.flag()
            cameras.state.withLock { $0.refuses = refuses }
        case .lose:
            cameras.state.withLock { $0.ended }?("the camera was disconnected")
        case .time:
            clock.advance(.milliseconds(Int(input.integer(UInt16.self) % 5000)))
        case .wake:
            guest.advance(to: guest.now + .milliseconds(Int(input.integer(UInt16.self) % 2500)))
        case .check:
            camera.check()
        case .status:
            let status = camera.status()
            if status.state == .live, !status.settings.on {
                fatalError("usb-video: a camera that is off is live")
            }
        case .save:
            // What the device saves restores into another, which saves the same.
            guard let saved = try? device.capture() else { fatalError("usb-video: no state to save") }
            let other = USBVideoDevice(
                source: USBVideoDeviceTests.Source(), serial: "SERIAL", now: { guest.now }, after: { _, _ in })
            do {
                try other.restore(saved)
                guard try other.capture() == saved else { fatalError("usb-video: a restore saves differently") }
            } catch {
                fatalError("usb-video: its own state does not restore: \(error)")
            }
        }
    }

    // MARK: - Seeds, as USBVideoDeviceTests, MachineCameraTests and Linux's uvcvideo drive the device

    struct Program {
        var device = USBDeviceFuzz.Program()

        init(granted: Bool, on: Bool) {
            device.program.flag(granted)
            device.program.flag(on)
        }

        mutating func host(_ operation: HostOperation) {
            device.operation(.host)
            device.program.choice(operation.rawValue, of: HostOperation.allCases.count)
        }

        mutating func read(_ length: UInt32) {
            host(.read)
            device.program.integer(length)
        }

        mutating func time(milliseconds: UInt16) {
            host(.time)
            device.program.integer(milliseconds)
        }

        mutating func wake(milliseconds: UInt16) {
            host(.wake)
            device.program.integer(milliseconds)
        }

        // SET_CUR of the probe or the commit, with UVC 1.5's 48 bytes or an older host's fewer.
        mutating func set(_ selector: UInt16, format: UInt8, frame: UInt8, interval: UInt32, length: Int = 48) {
            var block = UVCStreamControl()
            block.hint = 1
            block.formatIndex = format
            block.frameIndex = frame
            block.frameInterval = interval
            device.control(
                USBSetup(requestType: 0x21, request: 0x01, value: selector << 8, index: 1, length: UInt16(length)),
                Array(block.bytes.prefix(length)))
        }

        mutating func get(_ selector: UInt16, _ request: UInt8, length: UInt16 = 48) {
            device.control(
                USBSetup(requestType: 0xA1, request: request, value: selector << 8, index: 1, length: length))
        }
    }

    static var seeds: [FuzzSeed] {
        // uvcvideo's probe: GET_DEF and SET_CUR, GET_CUR, then on streamon the commit, reads and the halt it clears.
        var linux = Program(granted: true, on: true)
        linux.device.describe(configurationLength: 512)
        linux.device.control(USBSetup(requestType: 0x01, request: 0x0B, value: 0, index: 1))
        linux.get(1, 0x87)
        linux.set(1, format: 1, frame: 1, interval: 333_333)
        linux.get(1, 0x81)
        linux.set(1, format: 2, frame: 1, interval: 333_333)
        linux.set(2, format: 2, frame: 1, interval: 333_333)
        linux.host(.frame)
        linux.device.program.bytes([0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9])
        for _ in 0..<3 {
            linux.read(16_384)
            linux.wake(milliseconds: 34)
            linux.time(milliseconds: 34)
        }
        linux.host(.status)
        linux.host(.save)
        linux.device.control(USBSetup(requestType: 0x02, request: 0x01, value: 0, index: 0x81))
        linux.time(milliseconds: 2100)
        linux.host(.check)

        // Windows' ranges: GET_INFO, GET_LEN, GET_MIN and GET_MAX of the probe, UVC 1.1's length, the error code after
        // a refused format; then MJPEG under an agent's lease, a camera that goes away and one that does not start.
        var windows = Program(granted: false, on: true)
        windows.device.describe(configurationLength: 512)
        windows.get(1, 0x86, length: 1)
        windows.get(1, 0x85, length: 2)
        windows.get(1, 0x82)
        windows.get(1, 0x83)
        windows.set(1, format: 3, frame: 1, interval: 0)
        windows.device.control(USBSetup(requestType: 0xA1, request: 0x81, value: 0x0200, index: 0, length: 1))
        windows.set(1, format: 1, frame: 2, interval: 666_666, length: 34)
        windows.set(2, format: 1, frame: 2, interval: 666_666, length: 34)
        windows.host(.answer)
        windows.device.program.flag(true)
        windows.read(1 << 20)
        windows.host(.agent)
        windows.device.program.flag(true)
        windows.wake(milliseconds: 70)
        windows.read(1 << 20)
        windows.host(.agent)
        windows.device.program.flag(false)
        windows.host(.lose)
        windows.host(.refuse)
        windows.device.program.flag(true)
        windows.time(milliseconds: 1100)
        windows.read(512)
        windows.host(.settings)
        windows.device.program.flag(false)
        windows.device.program.choice(1, of: 3)

        return [
            FuzzSeed("linux", linux.device.program.bytes),
            FuzzSeed("windows", windows.device.program.bytes),
        ]
    }
}

import CoreGraphics
import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

// A GPU of several scanouts, each a display of its own: num_scanouts, GET_DISPLAY_INFO, an EDID and a preferred size
// each, scanouts on their own resources or parts of one, flushes, the cursor, resets and saved state (ADR-0188).
@Suite(.timeLimit(.minutes(1))) struct VirtioGPUScanoutTests {
    final class Seen: Sendable {
        let presents = Mutex<[Int]>([])
        let changes = Mutex<[Int]>([])
    }

    let seen = Seen()
    let driver: VirtioDriver
    let gpu: VirtioGPU

    init() {
        (driver, gpu) = Self.driven(scanouts: 2, seen: seen)
    }

    static func driven(scanouts: Int, seen: Seen = Seen()) -> (VirtioDriver, VirtioGPU) {
        let driver = VirtioDriver()
        let sender = driver.interruptSender
        let gpu = VirtioGPU(
            memory: driver.memory, width: 1920, height: 1200, scanouts: scanouts,
            presented: { scanout, _, _, _ in seen.presents.withLock { $0.append(scanout) } },
            changed: { scanout in seen.changes.withLock { $0.append(scanout) } },
            interruptLine: sender.line, sendMessage: sender.message)
        driver.attach(gpu)
        driver.start(
            features: VirtioPCIFunction.version1 | VirtioGPU.edidFeature, queueSizes: [16, 16], vectors: true)
        return (driver, gpu)
    }

    @discardableResult
    func command(_ request: [UInt8], responseLength: Int = 24) -> Data {
        Data(VirtioGPUTests.commands([request], responseLength: responseLength, on: driver, gpu)[0])
    }

    func type(of response: Data) -> UInt32 {
        response.count >= 4 ? response.le(UInt32.self, at: 0) : 0
    }

    // A resource of `width` by `height` B8G8R8X8 pixels, backed by fresh memory filled with `fill`, its pixels
    // transferred; returns where its backing is.
    @discardableResult
    func resource(_ id: UInt32, width: Int, height: Int, fill: [UInt8]) -> UInt64 {
        let length = width * height * 4
        let backing = driver.allocate(length)
        driver.memory.write(Data((0..<width * height).flatMap { _ in fill }), at: backing)
        #expect(
            type(
                of: command(
                    VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(id, 2, UInt32(width), UInt32(height))))
                == 0x1100)
        let entry = AML.bytes(backing) + AML.bytes(UInt32(length)) + AML.bytes(UInt32(0))
        #expect(type(of: command(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(id, 1) + entry)) == 0x1100)
        let transfer =
            VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, UInt32(width), UInt32(height), 0, 0, id, 0)
        #expect(type(of: command(transfer)) == 0x1100)
        return backing
    }

    func setScanout(_ scanout: UInt32, x: UInt32 = 0, width: UInt32, height: UInt32, resource: UInt32) -> UInt32 {
        type(
            of: command(
                VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(x, 0, width, height, scanout, resource)))
    }

    func flush(x: UInt32 = 0, width: UInt32, height: UInt32, resource: UInt32) {
        #expect(
            type(
                of: command(
                    VirtioGPURequests.header(0x0104) + VirtioGPURequests.words(x, 0, width, height, resource, 0)))
                == 0x1100)
    }

    // The red, green and blue of an image's top left pixel.
    static func firstPixel(_ image: CGImage?) -> [UInt8]? {
        image.map { Array(VirtioGPUTests.pixels(of: $0).prefix(3)) }
    }

    @Test func offersItsScanoutsInItsConfiguration() {
        #expect(driver.configuration(8, width: 4) == 2, "num_scanouts")
        #expect(driver.configuration(12, width: 4) == 0, "num_capsets")
        let (four, _) = Self.driven(scanouts: 4)
        #expect(four.configuration(8, width: 4) == 4)
    }

    @Test func displayInfoEnablesEveryScanoutSideBySide() {
        _ = gpu.setPreferredSize(width: 1280, height: 800, scanout: 1)
        let info = command(VirtioGPURequests.header(0x0100), responseLength: 408)
        #expect(type(of: info) == 0x1101)
        func mode(_ index: Int) -> [UInt32] {
            (0..<6).map { info.le(UInt32.self, at: 24 + index * 24 + $0 * 4) }
        }
        #expect(mode(0) == [0, 0, 1920, 1200, 1, 0])
        #expect(mode(1) == [1920, 0, 1280, 800, 1, 0], "beside scanout 0, at its own size")
        #expect(mode(2) == [0, 0, 0, 0, 0, 0], "a scanout the device lacks is not enabled")
    }

    @Test func eachScanoutHasItsOwnEDID() {
        _ = gpu.setPreferredSize(width: 1280, height: 800, scanout: 1)
        func preferredWidth(_ scanout: UInt32) -> Int? {
            let reply = command(
                VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(scanout, 0), responseLength: 1056)
            guard type(of: reply) == 0x1104 else { return nil }
            let edid = [UInt8](reply.dropFirst(32).prefix(128))
            return Int(edid[56]) | Int(edid[58] >> 4) << 8
        }
        #expect(preferredWidth(0) == 1920 && preferredWidth(1) == 1280)
        #expect(
            type(of: command(VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(2, 0), responseLength: 1056))
                == 0x1202)
    }

    @Test func setsUpEachScanoutOnItsOwnResource() throws {
        resource(1, width: 4, height: 2, fill: [255, 0, 0, 0])
        resource(2, width: 6, height: 2, fill: [0, 255, 0, 0])
        #expect(gpu.size(of: 1) == nil && gpu.image(of: 1) == nil, "nothing until the driver sets it up")

        #expect(setScanout(0, width: 4, height: 2, resource: 1) == 0x1100)
        #expect(setScanout(1, width: 6, height: 2, resource: 2) == 0x1100)
        #expect(setScanout(2, width: 6, height: 2, resource: 2) == 0x1202, "invalid scanout id")

        #expect(gpu.size(of: 0)?.width == 4 && gpu.size(of: 1)?.width == 6)
        #expect(Self.firstPixel(gpu.image(of: 0)) == [0, 0, 255] && Self.firstPixel(gpu.image(of: 1)) == [0, 255, 0])
        #expect(seen.presents.withLock { $0 } == [0, 1])
        let display = gpu.display(1)
        #expect(display.size?.width == 6 && Self.firstPixel(display.image()) == [0, 255, 0])

        // Off again: resource 0, and an unref of the resource it shows.
        #expect(setScanout(1, width: 0, height: 0, resource: 0) == 0x1100)
        #expect(gpu.size(of: 1) == nil && gpu.size(of: 0)?.width == 4)
        #expect(type(of: command(VirtioGPURequests.header(0x0102) + VirtioGPURequests.words(1, 0))) == 0x1100)
        #expect(gpu.size(of: 0) == nil)
    }

    // Linux can show two scanouts from one large framebuffer; a flush reaches each scanout its rectangle meets.
    @Test func aFlushReachesEveryScanoutThatShowsTheResource() {
        resource(1, width: 8, height: 2, fill: [0, 0, 255, 0])
        #expect(setScanout(0, width: 4, height: 2, resource: 1) == 0x1100)
        #expect(setScanout(1, x: 4, width: 4, height: 2, resource: 1) == 0x1100)
        let before = (gpu.frameCount(of: 0), gpu.frameCount(of: 1))
        seen.presents.withLock { $0 = [] }

        flush(width: 4, height: 2, resource: 1)
        #expect(gpu.frameCount(of: 0) == before.0 + 1 && gpu.frameCount(of: 1) == before.1, "only scanout 0's part")
        flush(x: 2, width: 6, height: 2, resource: 1)
        #expect(gpu.frameCount(of: 0) == before.0 + 2 && gpu.frameCount(of: 1) == before.1 + 1)
        #expect(seen.presents.withLock { $0 } == [0, 0, 1])
        #expect(gpu.isDrawn(of: 0) && gpu.isDrawn(of: 1), "each saw a colour in its own part")
    }

    @Test func eachScanoutCountsItsOwnFrames() {
        resource(1, width: 4, height: 2, fill: [9, 9, 9, 0])
        resource(2, width: 4, height: 2, fill: [9, 9, 9, 0])
        #expect(setScanout(0, width: 4, height: 2, resource: 1) == 0x1100)
        #expect(setScanout(1, width: 4, height: 2, resource: 2) == 0x1100)
        seen.changes.withLock { $0 = [] }
        let first = gpu.frameCount(of: 0)

        flush(width: 4, height: 2, resource: 2)

        #expect(gpu.frameCount(of: 0) == first, "another scanout's frame is not this one's")
        #expect(seen.changes.withLock { $0 } == [1])
    }

    // As QEMU and Linux's cursor planes: a command changes the cursor of the scanout it names alone (ADR-0226).
    @Test func eachScanoutHasItsOwnCursor() throws {
        resource(1, width: 64, height: 64, fill: [0x80, 0x80, 0x80, 0])
        resource(2, width: 64, height: 64, fill: [0x80, 0x80, 0x80, 0])
        #expect(setScanout(0, width: 64, height: 64, resource: 1) == 0x1100)
        #expect(setScanout(1, width: 64, height: 64, resource: 2) == 0x1100)
        resource(3, width: 64, height: 64, fill: [0, 0, 255, 255])
        seen.changes.withLock { $0 = [] }

        let update = VirtioGPURequests.header(0x0300) + VirtioGPURequests.words(1, 0, 0, 0, 3, 0, 0, 0)
        #expect(type(of: command(update)) == 0x1100)

        #expect(Self.firstPixel(gpu.image(of: 1)) == [255, 0, 0], "drawn on scanout 1")
        #expect(Self.firstPixel(gpu.image(of: 0)) == [0x80, 0x80, 0x80])
        #expect(gpu.pointer == nil && gpu.pointer(onScanout: 1).map { [$0.x, $0.y] } == [0, 0])
        #expect(seen.changes.withLock { $0 } == [1])

        let moveWithoutCursor = VirtioGPURequests.header(0x0301) + VirtioGPURequests.words(0, 5, 5, 0, 0, 0, 0, 0)
        #expect(type(of: command(moveWithoutCursor)) == 0x1100)
        #expect(gpu.pointer == nil, "scanout 0 has no cursor to move")

        let move = VirtioGPURequests.header(0x0301) + VirtioGPURequests.words(1, 7, 9, 0, 0, 0, 0, 0)
        #expect(type(of: command(move)) == 0x1100)
        #expect(gpu.pointer(onScanout: 1).map { [$0.x, $0.y] } == [7, 9])

        let elsewhere = VirtioGPURequests.header(0x0301) + VirtioGPURequests.words(2, 5, 5, 0, 0, 0, 0, 0)
        #expect(type(of: command(elsewhere)) == 0x1100)
        #expect(gpu.pointer(onScanout: 1).map { [$0.x, $0.y] } == [7, 9], "a scanout the device lacks moves nothing")
    }

    // The single cursor vanished when the guest set one output's cursor plane, then turned another's off.
    @Test func hidingOneScanoutsCursorKeepsAnothers() {
        resource(1, width: 64, height: 64, fill: [0x80, 0x80, 0x80, 0])
        #expect(setScanout(0, width: 64, height: 64, resource: 1) == 0x1100)
        #expect(setScanout(1, width: 64, height: 64, resource: 1) == 0x1100)
        resource(3, width: 64, height: 64, fill: [0, 0, 255, 255])
        #expect(
            type(of: command(VirtioGPURequests.header(0x0300) + VirtioGPURequests.words(0, 10, 10, 0, 3, 0, 0, 0)))
                == 0x1100)
        #expect(
            type(of: command(VirtioGPURequests.header(0x0300) + VirtioGPURequests.words(1, 0, 0, 0, 0, 0, 0, 0)))
                == 0x1100)
        #expect(gpu.pointer.map { [$0.x, $0.y] } == [10, 10], "scanout 0's cursor stays")
        #expect(gpu.pointer(onScanout: 1) == nil)
    }

    @Test func eachScanoutTakesItsOwnSize() {
        let change = gpu.setPreferredSize(width: 1280, height: 800, scanout: 1)
        #expect(change.state == .announced && Self.events(of: driver) == 1)
        #expect(VirtioGPUTests.displayInfo(on: driver, gpu) == [1920, 1200], "scanout 0 keeps its size")

        VirtioGPUTests.clearEvents(1, on: driver)

        #expect(gpu.state(ofChange: change.number) == .acknowledged)
        let other = gpu.setPreferredSize(width: 1920, height: 1200, scanout: 0)
        #expect(other.state == .acknowledged, "scanout 0 already has the size and the driver read it")
        #expect(gpu.state(ofChange: change.number) == .acknowledged, "a change of another scanout leaves it")
        #expect(gpu.setPreferredSize(width: 1280, height: 800, scanout: 2).state == .failed("the GPU has no scanout 2"))
    }

    @Test func aClearWithoutDisplayInfoFailsEveryAnnouncedScanout() {
        let first = gpu.setPreferredSize(width: 1280, height: 800, scanout: 0)
        let second = gpu.setPreferredSize(width: 1600, height: 1000, scanout: 1)

        VirtioGPUTests.clearEvents(1, on: driver)

        for change in [first, second] {
            guard case .failed = gpu.state(ofChange: change.number) else {
                Issue.record("change \(change.number) did not fail")
                continue
            }
        }
    }

    // The sizes stay, as they describe the monitors; what the scanouts show goes.
    @Test func aResetTurnsEveryScanoutOff() {
        resource(1, width: 4, height: 2, fill: [1, 1, 1, 0])
        #expect(setScanout(0, width: 4, height: 2, resource: 1) == 0x1100)
        #expect(setScanout(1, width: 4, height: 2, resource: 1) == 0x1100)
        _ = gpu.setPreferredSize(width: 1280, height: 800, scanout: 1)
        seen.changes.withLock { $0 = [] }

        driver.setCommon(0x14, 0, width: 1)

        #expect(gpu.size(of: 0) == nil && gpu.size(of: 1) == nil)
        #expect(seen.changes.withLock { $0 } == [0, 1])
        driver.start(features: VirtioPCIFunction.version1 | VirtioGPU.edidFeature, queueSizes: [16, 16], vectors: true)
        let info = command(VirtioGPURequests.header(0x0100), responseLength: 408)
        #expect(info.le(UInt32.self, at: 24 + 24 + 8) == 1280, "scanout 1 kept its size")
    }

    @Test func savesAndRestoresEveryScanout() throws {
        resource(1, width: 4, height: 2, fill: [0, 0, 255, 0])
        resource(2, width: 4, height: 2, fill: [0, 255, 0, 0])
        #expect(setScanout(0, width: 4, height: 2, resource: 1) == 0x1100)
        #expect(setScanout(1, width: 4, height: 2, resource: 2) == 0x1100)
        flush(width: 4, height: 2, resource: 2)
        _ = gpu.setPreferredSize(width: 1280, height: 800, scanout: 1)
        let cursor = VirtioGPURequests.header(0x0300) + VirtioGPURequests.words(1, 1, 1, 0, 1, 0, 0, 0)
        #expect(type(of: command(cursor)) == 0x1100)
        gpu.quiesce()
        let saved = gpu.capture()
        gpu.resume()

        func device(scanouts: Int) -> VirtioGPU {
            VirtioGPU(
                memory: driver.memory, width: 1920, height: 1200, scanouts: scanouts, interruptLine: { _ in },
                sendMessage: { _, _ in })
        }
        let restored = device(scanouts: 2)
        try restored.restore(saved)
        #expect(restored.capture() == saved)
        #expect(restored.isDrawn(of: 1) && !restored.isDrawn(of: 0))
        #expect(Self.firstPixel(restored.image(of: 0)) == [255, 0, 0])
        guard case .gpu(let state) = saved else {
            Issue.record("not the GPU's state")
            return
        }
        #expect(state.scanouts.map(\.preferredWidth) == [1920, 1280])
        #expect(state.scanouts.map { $0.cursor != nil } == [false, true], "each scanout keeps its own cursor")

        let single = device(scanouts: 1)
        #expect(throws: HypervisorError.self, "another number of scanouts") { try single.restore(saved) }
        var unplugged = state
        unplugged.scanouts[1].isConnected = false
        #expect(throws: HypervisorError.self, "a scanout without a monitor on a GPU without ports") {
            try restored.restore(.gpu(unplugged))
        }
    }

    // MARK: - Ports (ADR-0226)

    static func ports(connected: Int, seen: Seen = Seen()) -> (VirtioDriver, VirtioGPU) {
        let driver = VirtioDriver()
        let sender = driver.interruptSender
        let gpu = VirtioGPU(
            memory: driver.memory, width: 1920, height: 1200, system: .linux, scanouts: 4, ports: true,
            connected: connected, presented: { scanout, _, _, _ in seen.presents.withLock { $0.append(scanout) } },
            changed: { scanout in seen.changes.withLock { $0.append(scanout) } }, interruptLine: sender.line,
            sendMessage: sender.message)
        driver.attach(gpu)
        driver.start(
            features: VirtioPCIFunction.version1 | VirtioGPU.edidFeature, queueSizes: [16, 16], vectors: true)
        return (driver, gpu)
    }

    // Each of `pmodes`' entries: x, y, width, height and enabled.
    static func modes(on driver: VirtioDriver, _ gpu: VirtioGPU) -> [[UInt32]] {
        let info = Data(
            VirtioGPUTests.commands([VirtioGPURequests.header(0x0100)], responseLength: 408, on: driver, gpu)[0])
        return (0..<4).map { index in (0..<5).map { info.le(UInt32.self, at: 24 + index * 24 + $0 * 4) } }
    }

    @Test func aGPUOfPortsOffersFourAndEnablesTheConnectedOnes() {
        let (driver, gpu) = Self.ports(connected: 2)
        #expect(gpu.scanoutCount == 4 && gpu.connections == [0, 1])
        #expect(driver.configuration(8, width: 4) == 4, "num_scanouts")
        let modes = Self.modes(on: driver, gpu)
        #expect(modes.map { $0[4] } == [1, 1, 0, 0])
        #expect(modes[1][0] == 1920, "side by side from port 0")
    }

    @Test func aConnectionChangeRaisesOneEventForTheBurst() {
        let (driver, gpu) = Self.ports(connected: 1)
        let messages = { driver.interrupts.messages.withLock { $0.count } }
        let before = messages()
        gpu.setConnections([0, 1, 2])
        gpu.setConnections([0, 1, 2, 3])
        #expect(messages() == before + 1, "a second change before the clear raises none")
        #expect(Self.events(of: driver) == 1)
        #expect(Self.modes(on: driver, gpu).map { $0[4] } == [1, 1, 1, 1])
        VirtioGPUTests.clearEvents(1, on: driver)
        #expect(Self.events(of: driver) == 0)
        let cleared = messages()
        gpu.setConnections([0, 3], places: [3: (x: 100, y: 200)])
        #expect(messages() == cleared + 1)
        let modes = Self.modes(on: driver, gpu)
        #expect(modes.map { $0[4] } == [1, 0, 0, 1])
        #expect(modes[3].prefix(2) == [100, 200], "the place the host suggests")
        gpu.setConnections([])
        #expect(gpu.connections == [0], "port 0 stays")
    }

    @Test func eachPortsEDIDHasItsSerial() {
        let (driver, gpu) = Self.ports(connected: 4)
        for port in 0..<4 {
            let reply = Data(
                VirtioGPUTests.commands(
                    [VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(UInt32(port), 0)],
                    responseLength: 24 + 8 + 1024, on: driver,
                    gpu)[0])
            let edid = Array(reply.dropFirst(32))
            #expect(edid[12] == UInt8(port + 1) && edid[13...15] == [0, 0, 0])
            #expect(edid[90...94] == [0, 0, 0, 0xFF, 0], "a display product serial descriptor")
        }
    }

    @Test func savesAndRestoresEachPortsConnection() throws {
        let (_, gpu) = Self.ports(connected: 3)
        gpu.quiesce()
        let saved = gpu.capture()
        gpu.resume()
        let (_, restored) = Self.ports(connected: 1)
        try restored.restore(saved)
        #expect(restored.connections == [0, 1, 2])
        guard case .gpu(var state) = saved else {
            Issue.record("not the GPU's state")
            return
        }
        state.scanouts[0].isConnected = false
        #expect(throws: HypervisorError.self, "port 0 stays connected") { try restored.restore(.gpu(state)) }
    }

    // 64 MiB a port and 64 MiB more, so that the largest display's mode change fits beside three others.
    @Test func aGPUOfPortsHasRoomForFourLargestDisplays() {
        let (_, gpu) = Self.ports(connected: 4)
        #expect(gpu.resourceLimit == 320 << 20)
        let (_, single) = Self.driven(scanouts: 1)
        #expect(single.resourceLimit == 256 << 20)
    }

    static func events(of driver: VirtioDriver) -> UInt64 {
        VirtioGPUTests.events(of: driver)
    }
}

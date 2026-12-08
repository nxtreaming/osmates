import CoreGraphics
import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Drives the GPU as a virtio driver does: PCI capabilities, the common configuration, a split virtqueue in a block
// of host memory posing as guest RAM, then the 2D commands and the display's size (ADR-0044).
@Suite(.timeLimit(.minutes(1))) struct VirtioGPUTests {
    let memory: GuestMemory
    let gpu: VirtioGPU
    let signals = Signals()

    final class Signals: Sendable {
        let line = Mutex(false)
        let messages = Mutex<[(UInt64, UInt32)]>([])
        let presents = Mutex(0)
        let drawn = Mutex<[Bool]>([])
        let next = Mutex<UInt16>(0)
        let changes = Mutex(0)
        // Each scanout's cursor shape as the device gave it, with its hot spot, or none.
        let cursors = Mutex<[(scanout: Int, hot: [Int]?)]>([])
    }
    static let base: UInt64 = 0x4000_0000
    static let descriptors = base + 0x1000
    static let driverArea = base + 0x2000
    static let deviceArea = base + 0x3000
    static let request = base + 0x4000
    static let response = base + 0x8000
    static let framebuffer = base + 0x10000
    static let queueSize = 16

    init() {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        memory = GuestMemory(base: Self.base, size: 1 << 20, pointer: pointer)
        let signals = signals
        gpu = VirtioGPU(
            memory: memory, width: 1920, height: 1200,
            presented: { _, _, _, isDrawn in
                signals.presents.withLock { $0 += 1 }
                signals.drawn.withLock { $0.append(isDrawn) }
            },
            changed: { _ in signals.changes.withLock { $0 += 1 } },
            cursorChanged: { scanout, shape in
                signals.cursors.withLock { $0.append((scanout, shape.map { [$0.hotX, $0.hotY] })) }
            },
            interruptLine: { level in signals.line.withLock { $0 = level } },
            sendMessage: { address, data in signals.messages.withLock { $0.append((address, data)) } })
        gpu.writeConfiguration(0b110, at: 0x04, width: 2)
        gpu.writeConfiguration(0x1000_0000, at: 0x10, width: 4)
    }

    // MARK: - Driver

    func common(_ offset: UInt64, width: Int = 4) -> UInt64 {
        gpu.readBAR(0, at: offset, width: width)
    }

    func setCommon(_ offset: UInt64, _ value: UInt64, width: Int = 4) {
        gpu.writeBAR(0, value, at: offset, width: width)
    }

    // The initialization sequence of 3.1.1, with the control queue at a size of 16.
    func start(features: UInt64 = VirtioPCIFunction.version1) {
        setCommon(0x14, 0, width: 1)
        setCommon(0x14, 1, width: 1)
        setCommon(0x14, 3, width: 1)
        setCommon(0x08, 0)
        setCommon(0x0C, features & 0xFFFF_FFFF)
        setCommon(0x08, 1)
        setCommon(0x0C, features >> 32)
        setCommon(0x14, 11, width: 1)
        setCommon(0x16, 0, width: 2)
        setCommon(0x18, UInt64(Self.queueSize), width: 2)
        setCommon(0x20, Self.descriptors & 0xFFFF_FFFF)
        setCommon(0x24, Self.descriptors >> 32)
        setCommon(0x28, Self.driverArea, width: 8)
        setCommon(0x30, Self.deviceArea, width: 8)
        setCommon(0x1C, 1, width: 2)
        setCommon(0x14, 15, width: 1)
    }

    // Puts a request and room for its response in the queue, notifies the device, and returns what it wrote.
    @discardableResult
    func send(_ request: [UInt8], responseLength: Int = 24, extra: Data? = nil) -> Data {
        let index = signals.next.withLock { next -> UInt16 in
            defer { next &+= 1 }
            return next
        }
        memory.write(Data(request), at: Self.request)
        var chain: [(UInt64, Int, UInt16)] = [(Self.request, request.count, 1)]
        if let extra {
            memory.write(extra, at: Self.request + 0x1000)
            chain.append((Self.request + 0x1000, extra.count, 1))
        }
        chain.append((Self.response, responseLength, 2))
        for (position, entry) in chain.enumerated() {
            let descriptor = Self.descriptors + UInt64(position) * 16
            memory.store(entry.0, at: descriptor)
            memory.store(UInt32(entry.1), at: descriptor + 8)
            memory.store(entry.2, at: descriptor + 12)
            memory.store(UInt16(position + 1), at: descriptor + 14)
        }
        memory.store(UInt16(0), at: Self.driverArea + 4 + UInt64(Int(index) % Self.queueSize) * 2)
        memory.store(index &+ 1, at: Self.driverArea + 2)
        gpu.writeBAR(0, 0, at: 0x3000, width: 2)
        gpu.finishWork()
        let used = Self.deviceArea + 4 + UInt64(Int(index) % Self.queueSize) * 8
        #expect(memory.load(UInt16.self, at: Self.deviceArea + 2) == index &+ 1, "the used index follows")
        #expect(memory.load(UInt32.self, at: used) == 0, "the chain's head")
        let written = Int(memory.load(UInt32.self, at: used + 4) ?? 0)
        return memory.read(Self.response, count: written) ?? Data()
    }

    func type(of response: Data) -> UInt32 {
        response.count >= 4 ? response.le(UInt32.self, at: 0) : 0
    }

    // A resource of 4 by 2 pixels with the framebuffer as its backing, on the scanout.
    func makeScanout(format: UInt32 = 2) {
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, format, 4, 2))) == 0x1100)
        let entry = Data(AML.bytes(Self.framebuffer) + AML.bytes(UInt32(32)) + AML.bytes(UInt32(0)))
        #expect(
            type(of: send(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(1, 1), extra: entry)) == 0x1100)
        #expect(type(of: send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 4, 2, 0, 1))) == 0x1100)
    }

    // MARK: - Transport

    @Test func isAModernVirtioDeviceWithItsStructuresInBAR0() {
        #expect(gpu.readConfiguration(at: 0x00, width: 4) == 0x1050_1AF4, "virtio, device type 16")
        #expect(gpu.readConfiguration(at: 0x08, width: 4) == 0x0380_0001, "a display controller, revision 1")
        #expect(gpu.readConfiguration(at: 0x2C, width: 4) == 0x1101_1AF4, "OSMates' subsystem")
        var types: [UInt8: (offset: UInt64, length: UInt64)] = [:]
        var pointer = Int(gpu.readConfiguration(at: 0x34, width: 1))
        var identifiers: [UInt8] = []
        while pointer != 0 {
            let identifier = UInt8(gpu.readConfiguration(at: pointer, width: 1))
            identifiers.append(identifier)
            if identifier == 0x09 {
                #expect(gpu.readConfiguration(at: pointer + 4, width: 1) == 0, "in BAR 0")
                types[UInt8(gpu.readConfiguration(at: pointer + 3, width: 1))] = (
                    gpu.readConfiguration(at: pointer + 8, width: 4), gpu.readConfiguration(at: pointer + 12, width: 4)
                )
            }
            pointer = Int(gpu.readConfiguration(at: pointer + 1, width: 1))
        }
        #expect(identifiers == [0x11, 0x09, 0x09, 0x09, 0x09, 0x09], "MSI-X, then the five virtio structures")
        #expect(types[1]?.offset == 0 && types[1]?.length == 0x40, "common configuration")
        #expect(types[2]?.offset == 0x3000 && types[2]?.length == 8, "notifications for two queues")
        #expect(types[3]?.offset == 0x1000, "ISR status")
        #expect(types[4]?.offset == 0x2000, "device configuration")
        #expect(types[5] != nil, "configuration access")
        #expect(common(0x12, width: 2) == 2, "two queues")
        #expect(gpu.readBAR(0, at: 0x2008, width: 4) == 1, "one scanout")
    }

    // ADR-0057: VGA for Linux alone.
    @Test(arguments: [
        (GuestOperatingSystem?.some(.linux), UInt32(0x0300_0001)), (.windows, 0x0380_0001), (.freeBSD, 0x0380_0001),
        (nil, 0x0380_0001),
    ])
    func isVGAForALinuxGuestAlone(system: GuestOperatingSystem?, classAndRevision: UInt32) {
        let gpu = VirtioGPU(
            memory: memory, width: 1280, height: 800, system: system, interruptLine: { _ in }, sendMessage: { _, _ in })
        #expect(gpu.readConfiguration(at: 0x08, width: 4) == UInt64(classAndRevision), "\(String(describing: system))")
    }

    @Test func negotiatesVersion1AndRefusesWhatItDidNotOffer() {
        setCommon(0x00, 0)
        #expect(common(0x04) == 0b10 | 1 << 28 | 1 << 29, "EDID, indirect descriptors and the event index")
        setCommon(0x00, 1)
        #expect(common(0x04) == 1, "VIRTIO_F_VERSION_1")
        setCommon(0x00, 2)
        #expect(common(0x04) == 0)

        start(features: VirtioPCIFunction.version1 | 0b10)
        #expect(common(0x14, width: 1) == 15)
        #expect(common(0x1C, width: 2) == 1)
        #expect(common(0x20, width: 8) == Self.descriptors)

        // Without VIRTIO_F_VERSION_1, or with a feature the device lacks, FEATURES_OK does not stick.
        for features in [0b10, VirtioPCIFunction.version1 | 1 << 34] as [UInt64] {
            setCommon(0x14, 0, width: 1)
            #expect(common(0x14, width: 1) == 0 && common(0x1C, width: 2) == 0, "a reset disables the queues")
            setCommon(0x14, 3, width: 1)
            setCommon(0x08, 0)
            setCommon(0x0C, features & 0xFFFF_FFFF)
            setCommon(0x08, 1)
            setCommon(0x0C, features >> 32)
            setCommon(0x14, 11, width: 1)
            #expect(common(0x14, width: 1) == 3)
        }
    }

    @Test func interruptsThroughINTxUntilMSIXIsOn() {
        start()
        send(VirtioGPURequests.header(0x0100), responseLength: 408)
        #expect(signals.line.withLock { $0 })
        #expect(gpu.readBAR(0, at: 0x1000, width: 1) == 1, "a queue interrupt")
        #expect(!signals.line.withLock { $0 }, "reading the ISR status deasserts it")
        #expect(gpu.readBAR(0, at: 0x1000, width: 1) == 0)

        // Vector 1 for the control queue, unmasked, with MSI-X enabled.
        setCommon(0x16, 0, width: 2)
        setCommon(0x1A, 1, width: 2)
        #expect(common(0x1A, width: 2) == 1)
        setCommon(0x1A, 7, width: 2)
        #expect(common(0x1A, width: 2) == 0xFFFF, "no such vector")
        setCommon(0x1A, 1, width: 2)
        gpu.writeBAR(0, 0x0802_0040, at: 0x4010, width: 4)
        gpu.writeBAR(0, 99, at: 0x4018, width: 4)
        gpu.writeBAR(0, 0, at: 0x401C, width: 4)
        gpu.writeConfiguration(0x8000, at: 0x42, width: 2)
        send(VirtioGPURequests.header(0x0100), responseLength: 408)
        #expect(signals.messages.withLock { $0.map(\.1) } == [99])
        #expect(!signals.line.withLock { $0 })

        // The driver asks for no interrupt while it polls (2.7.7).
        memory.store(UInt16(1), at: Self.driverArea)
        send(VirtioGPURequests.header(0x0100), responseLength: 408)
        #expect(signals.messages.withLock { $0.count } == 1)
    }

    @Test func readsItsRegistersThroughTheConfigurationAccessCapability() {
        var pointer = Int(gpu.readConfiguration(at: 0x34, width: 1))
        var window = 0
        while pointer != 0 {
            if gpu.readConfiguration(at: pointer + 3, width: 1) == 5 { window = pointer }
            pointer = Int(gpu.readConfiguration(at: pointer + 1, width: 1))
        }
        // The number of queues, a 16-bit field at offset 0x12 of the common configuration.
        gpu.writeConfiguration(0, at: window + 4, width: 1)
        gpu.writeConfiguration(0x12, at: window + 8, width: 4)
        gpu.writeConfiguration(2, at: window + 12, width: 4)
        #expect(gpu.readConfiguration(at: window + 16, width: 2) == 2)
        #expect(gpu.readConfiguration(at: window + 8, width: 4) == 0x12)
        // A write through the window selects the second queue.
        gpu.writeConfiguration(0x16, at: window + 8, width: 4)
        gpu.writeConfiguration(1, at: window + 16, width: 2)
        #expect(common(0x16, width: 2) == 1)
    }

    @Test func aChainThatLoopsNeedsAReset() {
        start()
        memory.store(Self.request, at: Self.descriptors)
        memory.store(UInt32(24), at: Self.descriptors + 8)
        memory.store(UInt16(1), at: Self.descriptors + 12)
        memory.store(UInt16(0), at: Self.descriptors + 14)
        memory.store(UInt16(0), at: Self.driverArea + 4)
        memory.store(UInt16(1), at: Self.driverArea + 2)
        gpu.writeBAR(0, 0, at: 0x3000, width: 2)
        gpu.finishWork()
        #expect(common(0x14, width: 1) & 64 != 0, "DEVICE_NEEDS_RESET")
        #expect(gpu.readBAR(0, at: 0x1000, width: 1) == 2, "a configuration change")
    }

    // MARK: - Commands

    @Test func tellsItsDisplayAndEDID() throws {
        start()
        let info = send(VirtioGPURequests.header(0x0100, fence: 77), responseLength: 408)
        #expect(info.count == 408)
        #expect(type(of: info) == 0x1101)
        #expect(info.le(UInt32.self, at: 4) == 1 && info.le(UInt64.self, at: 8) == 77, "the fence comes back")
        #expect((0..<6).map { info.le(UInt32.self, at: 24 + $0 * 4) } == [0, 0, 1920, 1200, 1, 0])
        #expect(info.le(UInt32.self, at: 48 + 16) == 0, "the second scanout is not enabled")

        let reply = send(VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(0, 0), responseLength: 1056)
        #expect(type(of: reply) == 0x1104)
        #expect(reply.le(UInt32.self, at: 24) == 256, "the base block and a CTA-861 extension (ADR-0189)")
        let edid = [UInt8](reply.dropFirst(32).prefix(128))
        #expect(Array(edid[0..<8]) == [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])
        #expect(Array(edid[8..<12]) == [0x3E, 0x6D, 0x01, 0x00], "OSM, product 1 (ADR-0057)")
        #expect(edid.reduce(0, &+) == 0 && edid[126] == 1, "the checksum, and one extension")
        let cta = [UInt8](reply.dropFirst(160).prefix(128))
        #expect(Array(cta[0..<4]) == [0x02, 0x03, 0x04, 0x02] && cta.reduce(0, &+) == 0, "CTA-861 version 3")
        #expect(Array(cta[4..<6]) == [0xD4, 0x7B], "1920 by 1200 at 120 Hz, 317.00 MHz")
        #expect(Array(edid[18..<20]) == [1, 4], "EDID 1.4")
        // The preferred mode: 1920 by 1200 with 160 pixels of blanking, CVT's reduced blanking at 154 MHz.
        #expect(Array(edid[54..<56]) == [0x28, 0x3C], "154.00 MHz")
        #expect(Int(edid[56]) | Int(edid[58] >> 4) << 8 == 1920 && Int(edid[57]) | Int(edid[58] & 0xF) << 8 == 160)
        #expect(Int(edid[59]) | Int(edid[61] >> 4) << 8 == 1200 && Int(edid[60]) | Int(edid[61] & 0xF) << 8 == 35)
        #expect(Array(edid[38..<40]) == [129, 0xC0], "1280 by 720, 16:9, 60 Hz")
        #expect(String(decoding: edid[77..<84], as: UTF8.self) == "OSMates" && edid[75] == 0xFC, "the display's name")
        #expect(
            type(of: send(VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(1, 0), responseLength: 1056))
                == 0x1202)
    }

    @Test func showsWhatTheGuestTransfersAndFlushes() throws {
        start()
        #expect(gpu.image() == nil)
        makeScanout()
        #expect(signals.presents.withLock { $0 } == 1)
        // Blue, green, red and white in the first row, as B8G8R8X8.
        memory.write(Data([255, 0, 0, 0, 0, 255, 0, 0, 0, 0, 255, 0, 255, 255, 255, 0]), at: Self.framebuffer)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 4, 2, 0, 0, 1, 0))) == 0x1100
        )
        let frames = gpu.frameCount
        #expect(type(of: send(VirtioGPURequests.header(0x0104) + VirtioGPURequests.words(0, 0, 4, 2, 1, 0))) == 0x1100)
        #expect(gpu.frameCount == frames + 1 && signals.presents.withLock { $0 } == 2)
        #expect(gpu.size?.width == 4 && gpu.size?.height == 2)
        let image = try #require(gpu.image())
        #expect(
            Self.pixels(of: image).prefix(16) == [0, 0, 255, 255, 0, 255, 0, 255, 255, 0, 0, 255, 255, 255, 255, 255])

        // A part of the second row, from where it is in the backing.
        memory.write(Data([1, 2, 3, 0, 4, 5, 6, 0]), at: Self.framebuffer + 16 + 8)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(2, 1, 2, 1, 24, 0, 1, 0)))
                == 0x1100)
        let updated = Self.pixels(of: try #require(gpu.image()))
        #expect(Array(updated[16..<32]) == [0, 0, 0, 255, 0, 0, 0, 255, 3, 2, 1, 255, 6, 5, 4, 255])

        // Disabling the scanout, or a reset, leaves nothing to show.
        #expect(type(of: send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 0, 0, 0, 0))) == 0x1100)
        #expect(gpu.image() == nil)
    }

    // Windows shows black while it changes the mode: viogpudo flushes the new scanout's empty framebuffer, and
    // Windows' first present is black too. The scanout is drawn once a flush shows a colour.
    @Test func aScanoutIsDrawnOnceAFlushShowsAColour() {
        start()
        let transfer = VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 4, 2, 0, 0, 1, 0)
        let flush = VirtioGPURequests.header(0x0104) + VirtioGPURequests.words(0, 0, 4, 2, 1, 0)
        makeScanout()
        send(transfer)
        send(flush)
        // Black, with the padding byte set.
        memory.write(Data([0, 0, 0, 255]), at: Self.framebuffer)
        send(transfer)
        send(flush)
        #expect(!gpu.isDrawn && signals.drawn.withLock { $0 } == [false, false, false])
        memory.write(Data([0, 0, 1, 0]), at: Self.framebuffer)
        send(transfer)
        send(flush)
        #expect(gpu.isDrawn && signals.drawn.withLock { $0 }.last == true)
        memory.write(Data(count: 32), at: Self.framebuffer)
        send(transfer)
        send(flush)
        #expect(gpu.isDrawn, "a black frame of a drawn scanout is the guest's")
        send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 4, 2, 0, 1))
        #expect(gpu.isDrawn, "the same resource again")

        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(2, 2, 4, 2))) == 0x1100)
        let entry = Data(AML.bytes(Self.framebuffer) + AML.bytes(UInt32(32)) + AML.bytes(UInt32(0)))
        #expect(
            type(of: send(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(2, 1), extra: entry)) == 0x1100)
        send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 4, 2, 0, 2))
        send(VirtioGPURequests.header(0x0104) + VirtioGPURequests.words(0, 0, 4, 2, 2, 0))
        #expect(!gpu.isDrawn, "a new mode's framebuffer")
        memory.write(Data([9, 0, 0, 0]), at: Self.framebuffer)
        send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 4, 2, 0, 0, 2, 0))
        send(VirtioGPURequests.header(0x0104) + VirtioGPURequests.words(0, 0, 4, 2, 2, 0))
        #expect(gpu.isDrawn)
        send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 0, 0, 0, 0))
        #expect(!gpu.isDrawn)
    }

    // Backing entries of any order and length, as a driver's pages are; a row may cross from one into the next.
    @Test func transfersRowsFromScatteredBacking() throws {
        start()
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 4, 2))) == 0x1100)
        // The resource's 32 bytes, as (where in the framebuffer, how many), with an empty entry among them.
        let pieces: [(UInt64, UInt32)] = [(24, 8), (0, 0), (16, 8), (4, 12), (0, 4)]
        var entries = Data()
        var position = 0
        for (start, length) in pieces {
            entries += AML.bytes(Self.framebuffer + start) + AML.bytes(length) + AML.bytes(UInt32(0))
            let values = (position..<position + Int(length)).map { UInt8($0 + 1) }
            memory.write(Data(values), at: Self.framebuffer + start)
            position += Int(length)
        }
        let attach = VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(1, UInt32(pieces.count))
        #expect(type(of: send(attach, extra: entries)) == 0x1100)
        #expect(type(of: send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 4, 2, 0, 1))) == 0x1100)

        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(1, 0, 2, 2, 4, 0, 1, 0))) == 0x1100
        )

        let pixels = Self.pixels(of: try #require(gpu.image()))
        #expect(Array(pixels[4..<12]) == [7, 6, 5, 255, 11, 10, 9, 255], "the first row, across two entries")
        #expect(Array(pixels[20..<28]) == [23, 22, 21, 255, 27, 26, 25, 255])
        #expect(Array(pixels[0..<4] + pixels[28..<32]) == [0, 0, 0, 255, 0, 0, 0, 255], "outside the rectangle")
    }

    @Test func refusesWhatDoesNotFit() {
        start()
        makeScanout()
        #expect(
            type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 4, 2))) == 0x1203,
            "the resource exists")
        #expect(
            type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(0, 2, 4, 2))) == 0x1203,
            "resource 0")
        #expect(
            type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(2, 9, 4, 2))) == 0x1205,
            "an unknown format")
        #expect(
            type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(2, 2, 16384, 16384))) == 0x1201,
            "1 GiB")
        #expect(
            type(of: send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 5, 2, 0, 1))) == 0x1205,
            "wider than the resource")
        #expect(
            type(of: send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 4, 2, 1, 1))) == 0x1202,
            "the second scanout")
        #expect(type(of: send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 4, 2, 0, 9))) == 0x1203)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 4, 3, 0, 0, 1, 0)))
                == 0x1205, "taller")
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 4, 2, 0, 0, 9, 0))) == 0x1203
        )
        #expect(type(of: send(VirtioGPURequests.header(0x0104) + VirtioGPURequests.words(0, 0, 4, 2, 9, 0))) == 0x1203)
        let outside = Data(AML.bytes(UInt64(0x9000_0000)) + AML.bytes(UInt32(32)) + AML.bytes(UInt32(0)))
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(3, 2, 4, 2))) == 0x1100)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(3, 1), extra: outside)) == 0x1205,
            "not in memory")
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 4, 2, 0, 0, 3, 0)))
                == 0x1200, "no backing")
        #expect(
            type(of: send(VirtioGPURequests.header(0x0208) + VirtioGPURequests.words(1, 0, 0, 0))) == 0x1200,
            "a 3D command")
        #expect(type(of: send([1, 2, 3])) == 0x1200, "less than a header")

        // Unreferencing the resource on the scanout disables it.
        #expect(type(of: send(VirtioGPURequests.header(0x0107) + VirtioGPURequests.words(1, 0))) == 0x1100)
        #expect(type(of: send(VirtioGPURequests.header(0x0102) + VirtioGPURequests.words(1, 0))) == 0x1100)
        #expect(gpu.image() == nil)
        #expect(type(of: send(VirtioGPURequests.header(0x0102) + VirtioGPURequests.words(1, 0))) == 0x1203)
    }

    // Each side is bounded before their product, which a guest's 32-bit sizes would overflow; a restore keeps the same
    // bounds.
    @Test func refusesAResourceTooLargeToHold() {
        start()
        #expect(
            type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 0xFFFF_FFFF, 0xFFFF_FFFF)))
                == 0x1205)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 0x8000_0000, 0x8000_0000)))
                == 0x1205)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 16385, 1))) == 0x1205,
            "wider than 16,384")
        #expect(
            type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 1, 16385))) == 0x1205,
            "taller than 16,384")
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 16384, 1))) == 0x1100)
    }

    @Test func drawsTheCursorTheGuestSets() throws {
        start()
        // A 64 by 48 scanout, grey, and a 64 by 64 cursor resource with one opaque red pixel at its hot spot.
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 64, 48))) == 0x1100)
        let screen = Data(AML.bytes(Self.framebuffer) + AML.bytes(UInt32(64 * 48 * 4)) + AML.bytes(UInt32(0)))
        #expect(
            type(of: send(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(1, 1), extra: screen)) == 0x1100)
        memory.write(Data(repeating: 0x80, count: 64 * 48 * 4), at: Self.framebuffer)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 64, 48, 0, 0, 1, 0)))
                == 0x1100)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 64, 48, 0, 1))) == 0x1100)
        let shape = Self.framebuffer + 0x10000
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(2, 1, 64, 64))) == 0x1100)
        let entry = Data(AML.bytes(shape) + AML.bytes(UInt32(64 * 64 * 4)) + AML.bytes(UInt32(0)))
        #expect(
            type(of: send(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(2, 1), extra: entry)) == 0x1100)
        memory.write(Data([0, 0, 255, 255]), at: shape + UInt64((3 * 64 + 2) * 4))
        #expect(
            type(of: send(VirtioGPURequests.header(0x0105) + VirtioGPURequests.words(0, 0, 64, 64, 0, 0, 2, 0)))
                == 0x1100)

        func pixel(_ x: Int, _ y: Int) throws -> [UInt8] {
            let pixels = Self.pixels(of: try #require(gpu.image()))
            return Array(pixels[(y * 64 + x) * 4..<(y * 64 + x) * 4 + 3])
        }
        // UPDATE_CURSOR puts the shape's top left corner at (8, 17), so its pixel (2, 3) is at (10, 20).
        #expect(try pixel(10, 20) == [0x80, 0x80, 0x80])
        cursor(0x0300, x: 8, y: 17, resource: 2, hotX: 2, hotY: 3)
        #expect(try pixel(10, 20) == [255, 0, 0])
        cursor(0x0301, x: 28, y: 37, resource: 0, hotX: 0, hotY: 0)
        #expect(
            try pixel(10, 20) == [0x80, 0x80, 0x80] && pixel(30, 40) == [255, 0, 0], "MOVE_CURSOR keeps the shape")
        cursor(0x0300, x: 28, y: 37, resource: 0, hotX: 0, hotY: 0)
        #expect(try pixel(30, 40) == [0x80, 0x80, 0x80], "resource 0 hides it")
    }

    // A flush and a cursor move each wake the window's view, which draws nothing otherwise.
    @Test func tellsOfEachFlushAndCursorMove() {
        start()
        #expect(type(of: send(VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 64, 48))) == 0x1100)
        let screen = Data(AML.bytes(Self.framebuffer) + AML.bytes(UInt32(64 * 48 * 4)) + AML.bytes(UInt32(0)))
        #expect(
            type(of: send(VirtioGPURequests.header(0x0106) + VirtioGPURequests.words(1, 1), extra: screen)) == 0x1100)
        #expect(
            type(of: send(VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 64, 48, 0, 1))) == 0x1100)
        let afterScanout = signals.changes.withLock { $0 }

        #expect(
            type(of: send(VirtioGPURequests.header(0x0104) + VirtioGPURequests.words(0, 0, 64, 48, 1, 0))) == 0x1100)
        let afterFlush = signals.changes.withLock { $0 }
        cursor(0x0301, x: 28, y: 37, resource: 0, hotX: 0, hotY: 0)

        #expect(afterFlush == afterScanout + 1)
        #expect(signals.changes.withLock { $0 } == afterFlush + 1)
    }

    // The device takes cursor commands on either queue; the test sends them on the control queue.
    func cursor(_ type: UInt32, x: UInt32, y: UInt32, resource: UInt32, hotX: UInt32, hotY: UInt32) {
        #expect(
            self.type(
                of: send(VirtioGPURequests.header(type) + VirtioGPURequests.words(0, x, y, 0, resource, hotX, hotY, 0)))
                == 0x1100)
    }

    // An image's pixels as red, green, blue and alpha, top row first.
    static func pixels(of image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        for index in stride(from: 3, to: pixels.count, by: 4) { pixels[index] = 255 }
        return pixels
    }
}

// The display's size while the machine runs: VIRTIO_GPU_EVENT_DISPLAY, the driver's acknowledgement and the memory
// viogpudo sizes its framebuffers from (ADR-0044).
extension VirtioGPUTests {
    // A GPU and its driver; with `vectors`, MSI-X is on with the configuration's vector 0 and the queues' 1 and 2,
    // whose messages carry 100, 101 and 102.
    static func driven(vectors: Bool = true, ready: Bool = true) -> (VirtioDriver, VirtioGPU) {
        let driver = VirtioDriver()
        let sender = driver.interruptSender
        let gpu = VirtioGPU(
            memory: driver.memory, width: 1920, height: 1200, interruptLine: sender.line,
            sendMessage: sender.message)
        driver.attach(gpu)
        driver.start(
            features: VirtioPCIFunction.version1 | VirtioGPU.edidFeature, queueSizes: [16, 16], vectors: vectors,
            ready: ready)
        return (driver, gpu)
    }

    // Sends commands on the control queue together, and returns their responses in the order they were sent.
    static func commands(_ requests: [[UInt8]], responseLength: Int, on driver: VirtioDriver, _ gpu: VirtioGPU)
        -> [[UInt8]]
    {
        let rooms = requests.map { request in
            let room = driver.room(responseLength)
            driver.post(on: 0, readable: [driver.buffer(request)], writable: [room])
            return room
        }
        driver.notify(0)
        gpu.finishWork()
        let used = driver.used(on: 0)
        return zip(rooms, used).map { room, entry in driver.read(room, count: entry.written) }
    }

    static func displayInfo(on driver: VirtioDriver, _ gpu: VirtioGPU) -> [Int] {
        let info = Data(commands([VirtioGPURequests.header(0x0100)], responseLength: 408, on: driver, gpu)[0])
        return [Int(info.le(UInt32.self, at: 32)), Int(info.le(UInt32.self, at: 36))]
    }

    static func events(of driver: VirtioDriver) -> UInt64 {
        driver.configuration(0, width: 4)
    }

    static func clearEvents(_ events: UInt64, on driver: VirtioDriver) {
        driver.setCommon(0x2004, events)
    }

    @Test func announcesANewSizeWithADisplayEvent() {
        let (driver, gpu) = Self.driven()
        let generation = driver.common(0x15, width: 1)
        #expect(Self.events(of: driver) == 0)

        let change = gpu.setPreferredSize(width: 1600, height: 1000)

        #expect(change.state == .announced)
        #expect(Self.events(of: driver) == 1, "VIRTIO_GPU_EVENT_DISPLAY")
        #expect(driver.common(0x15, width: 1) == generation + 1, "a new configuration generation")
        #expect(driver.messages == [100], "the configuration's vector")
    }

    @Test func waitsForDriverOKBeforeNotifying() {
        let (driver, gpu) = Self.driven(ready: false)

        let change = gpu.setPreferredSize(width: 1600, height: 1000)

        #expect(change.state == .pending("the display driver has not started"))
        #expect(driver.messages.isEmpty && !driver.line)
    }

    @Test func displayInfoAndEDIDGiveTheNewSize() {
        let (driver, gpu) = Self.driven()
        _ = gpu.setPreferredSize(width: 1600, height: 1000)

        #expect(Self.displayInfo(on: driver, gpu) == [1600, 1000])
        let reply = Self.commands(
            [VirtioGPURequests.header(0x010A) + VirtioGPURequests.words(0, 0)], responseLength: 1056, on: driver, gpu)[
                0]
        let edid = Array(reply[32..<160])
        #expect(Int(edid[56]) | Int(edid[58] >> 4) << 8 == 1600)
        #expect(Int(edid[59]) | Int(edid[61] >> 4) << 8 == 1000)
    }

    // viogpudo clears the event even when its GET_DISPLAY_INFO ran out of time and it took 1024x768 instead.
    @Test func acknowledgesOnlyAfterServingTheNewSize() {
        let (driver, gpu) = Self.driven()
        let change = gpu.setPreferredSize(width: 1600, height: 1000)
        _ = Self.displayInfo(on: driver, gpu)

        Self.clearEvents(1, on: driver)

        #expect(gpu.state(ofChange: change.number) == .acknowledged)
        #expect(Self.events(of: driver) == 0)
    }

    // Linux rings for GET_DISPLAY_INFO and clears the event at once, before the device's queue has run.
    @Test func aClearRightAfterTheDoorbellIsAnAcknowledgement() {
        let (driver, gpu) = Self.driven()
        let change = gpu.setPreferredSize(width: 1600, height: 1000)
        let room = driver.room(408)
        driver.post(on: 0, readable: [driver.buffer(VirtioGPURequests.header(0x0100))], writable: [room])

        driver.notify(0)
        Self.clearEvents(1, on: driver)
        gpu.finishWork()

        #expect(gpu.state(ofChange: change.number) == .acknowledged)
        let info = Data(driver.read(room, count: 408))
        #expect([info.le(UInt32.self, at: 32), info.le(UInt32.self, at: 36)] == [1600, 1000])
    }

    @Test func aClearWithoutDisplayInfoIsNotAnAcknowledgement() {
        let (driver, gpu) = Self.driven()
        let change = gpu.setPreferredSize(width: 1600, height: 1000)

        Self.clearEvents(1, on: driver)

        guard case .failed(let reason) = gpu.state(ofChange: change.number) else {
            Issue.record("the change did not fail")
            return
        }
        #expect(reason.contains("without reading the new size"))
    }

    @Test func writingEventsReadDoesNothing() {
        let (driver, gpu) = Self.driven()
        let change = gpu.setPreferredSize(width: 1600, height: 1000)

        driver.setCommon(0x2000, 1)

        #expect(Self.events(of: driver) == 1)
        #expect(gpu.state(ofChange: change.number) == .announced)
    }

    // viogpudo services ISR value 2, a configuration change alone, only with MSI-X.
    @Test func leavesTheChangePendingWithoutMSIX() {
        let (driver, gpu) = Self.driven(vectors: false)

        let change = gpu.setPreferredSize(width: 1600, height: 1000)

        #expect(change.state == .pending("the display driver does not use MSI-X"))
        #expect(driver.line && driver.interruptStatus() == 2, "the transport still notifies as the spec says")
    }

    @Test func anEventWithoutAClearStaysPending() {
        let (driver, gpu) = Self.driven()
        let change = gpu.setPreferredSize(width: 1600, height: 1000)
        _ = Self.displayInfo(on: driver, gpu)

        #expect(gpu.state(ofChange: change.number) == .announced)
        #expect(Self.events(of: driver) == 1)
        #expect(gpu.state(ofChange: gpu.setPreferredSize(width: 1280, height: 800).number) == .announced)
        #expect(gpu.state(ofChange: change.number) == nil, "a later size replaced it")
    }

    @Test func keepsTheSizeOverAReset() {
        let (driver, gpu) = Self.driven()
        _ = gpu.setPreferredSize(width: 1600, height: 1000)

        driver.start(features: VirtioPCIFunction.version1 | VirtioGPU.edidFeature, queueSizes: [16, 16])

        #expect(Self.displayInfo(on: driver, gpu) == [1600, 1000])
    }

    @Test func aResetClearsAPendingEvent() {
        let (driver, gpu) = Self.driven()
        let change = gpu.setPreferredSize(width: 1600, height: 1000)

        driver.setCommon(0x14, 0, width: 1)

        #expect(Self.events(of: driver) == 0)
        #expect(gpu.state(ofChange: change.number) == .pending("the driver reset the device"))
    }

    @Test func servesTheNewSizeAfterAResetAndDriverOK() {
        let (driver, gpu) = Self.driven(ready: false)
        _ = gpu.setPreferredSize(width: 2880, height: 1800)
        driver.setCommon(0x14, 15, width: 1)

        #expect(Self.displayInfo(on: driver, gpu) == [2880, 1800])
        // What the driver read and acknowledged before is acknowledged again at once.
        let change = gpu.setPreferredSize(width: 1280, height: 800)
        _ = Self.displayInfo(on: driver, gpu)
        Self.clearEvents(1, on: driver)
        #expect(gpu.state(ofChange: change.number) == .acknowledged)
        #expect(gpu.setPreferredSize(width: 1280, height: 800).state == .acknowledged)
        #expect(driver.messages == [101, 100, 101], "a GET_DISPLAY_INFO, the configuration change, another")
    }

    // viogpudo gives its framebuffers as much memory as BAR 0 has: one of 4088 x 4095 fits in 64 MiB.
    @Test func barZeroHoldsTheLargestFramebuffer() {
        let (_, gpu) = Self.driven()
        gpu.writeConfiguration(0xFFFF_FFFF, at: 0x10, width: 4)
        gpu.writeConfiguration(0xFFFF_FFFF, at: 0x14, width: 4)
        let mask = gpu.readConfiguration(at: 0x10, width: 4) & ~0xF | gpu.readConfiguration(at: 0x14, width: 4) << 32
        let size = ~mask &+ 1
        #expect(size == 64 << 20)
        #expect(4088 * 4095 * 4 <= size)
        gpu.writeConfiguration(0x1000_0000, at: 0x10, width: 4)
        gpu.writeConfiguration(0, at: 0x14, width: 4)
        #expect(gpu.readBAR(0, at: 0x12, width: 2) == 2, "the common configuration where it was")
        #expect(gpu.readBAR(0, at: 0x2008, width: 4) == 1, "the device configuration where it was")
    }

    @Test func answersControlCommandsInOrder() {
        let (driver, gpu) = Self.driven()
        let requests = (1...5).map { VirtioGPURequests.header(0x0100, fence: UInt64($0)) }

        let replies = Self.commands(requests, responseLength: 408, on: driver, gpu)

        #expect(replies.map { Data($0).le(UInt64.self, at: 8) } == [1, 2, 3, 4, 5])
    }

    // A vCPU that rings the doorbell does not wait for the commands: they run on the device's queue.
    @Test func processesTheControlQueueOffTheVCPU() {
        let driver = VirtioDriver()
        let sender = driver.interruptSender
        let threads = Mutex<[mach_port_t]>([])
        let gpu = VirtioGPU(
            memory: driver.memory, width: 1920, height: 1200,
            presented: { _, _, _, _ in threads.withLock { $0.append(pthread_mach_thread_np(pthread_self())) } },
            interruptLine: sender.line, sendMessage: sender.message)
        driver.attach(gpu)
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16, 16], vectors: true)

        _ = Self.commands(
            [
                VirtioGPURequests.header(0x0101) + VirtioGPURequests.words(1, 2, 4, 2),
                VirtioGPURequests.header(0x0103) + VirtioGPURequests.words(0, 0, 4, 2, 0, 1),
            ],
            responseLength: 24, on: driver, gpu)

        let ringing = pthread_mach_thread_np(pthread_self())
        #expect(threads.withLock { $0.count } == 1)
        #expect(threads.withLock { $0 }.allSatisfy { $0 != ringing })
    }
}

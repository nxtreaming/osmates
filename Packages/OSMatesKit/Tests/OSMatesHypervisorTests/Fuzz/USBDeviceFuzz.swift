import Darwin
import Foundation
import OSMatesApplication
import OSMatesTesting

@testable import OSMatesHypervisor

// OSMates' own USB devices, straight, with what a guest's driver sends their control and bulk endpoints: the
// keyboard, the tablet and the mouse with their reports by type and ID, the serial port the Windows agent opens, and
// the DVD drive over Bulk-Only and SCSI, empty or with a disc, which the person inserts, changes and ejects between
// commands (ADR-0152).
enum USBDeviceFuzz {
    enum Operation: Int, CaseIterable {
        case control, transferIn, transferOut, reset, suspend, host, command
    }

    static let hidProfiles: [(name: String, profile: USBHIDDevice.Profile)] = [
        ("keyboard", .keyboard), ("tablet", .tablet), ("mouse", .mouse),
    ]

    static let hid = target(name: "usb-hid", seeds: hidSeeds) { input in
        let device = USBHIDDevice(hidProfiles[input.choice(hidProfiles.count)].profile, notice: { _ in })
        device.connect {}
        run(device, &input) { input in
            let report = Data(input.bytes(upTo: 16))
            if input.flag() { device.send(report) } else { device.replaceUnread(with: report) }
        }
    }

    static let serial = target(name: "usb-serial", seeds: serialSeeds) { input in
        let device = USBSerialPort(serial: "0123456789AB")
        device.connect {}
        var host: FileHandle?
        run(device, &input) { input in
            switch input.choice(3) {
            case 0:
                guard host == nil, let opened = try? device.open() else { break }
                // Writes after the port hung up fail rather than raise SIGPIPE, as GuestAgentChannel's do.
                var on: Int32 = 1
                setsockopt(opened.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                host = opened
            case 1: try? host?.write(contentsOf: input.bytes(upTo: 256))
            default: host = nil
            }
        }
        device.reset()
    }

    static let storage = target(name: "usb-storage", seeds: storageSeeds) { input in
        let reader = BlockIOThreads(name: "usb-storage fuzz", count: 1, bufferSize: USBMassStorage.readSize)
        let drive = OpticalDrive(disc: input.flag() ? FuzzDisc.disc(large: true) : nil, serial: "0123456789AB")
        let device = USBMassStorage(drive: drive, serial: "0123456789AB", reader: reader)
        device.connect {}
        // The disc's reads finish before the next operation, so an input runs the same each time.
        run(device, &input, after: reader.drain) { input in
            if input.flag() {
                device.insert(FuzzDisc.disc(large: input.flag()))
            } else {
                _ = device.eject(force: input.flag())
            }
        }
        device.stop()
    }

    // The security key's HID side, whose reports go to a link that the input answers (ADR-0199).
    static let securityKey = target(name: "usb-security-key", seeds: securityKeySeeds) { input in
        let link = FakeSecurityKeyLink()
        let device = USBSecurityKey(link: link, serial: "0123456789AB")
        device.connect {}
        run(device, &input) { input in
            link.reply(Data(input.bytes(upTo: 64)))
        }
        device.stop()
    }

    private static func target(
        name: String, seeds: [FuzzSeed], body: @escaping @Sendable (inout FuzzInput) -> Void
    ) -> FuzzTarget {
        FuzzTarget(
            name: name, maximumSize: 4096, words: [0, 8, 13, 31, 36, 2048, 0x8_0000, 0x10_0000, 0x4342_5355],
            tokens: [Array("USBC".utf8)], seeds: seeds
        ) { bytes in
            var input = FuzzInput(bytes)
            body(&input)
        }
    }

    // The audio device's target runs it too, with its own host operations.
    static func run(
        _ device: any USBDevice, _ input: inout FuzzInput, after: () -> Void = {},
        host: (inout FuzzInput) -> Void
    ) {
        while !input.isExhausted {
            switch Operation.allCases[input.choice(Operation.allCases.count)] {
            case .control:
                let setup = USBSetup(packet: input.integer(UInt64.self))
                let transfer = device.controlTransfer(setup, data: Data(input.bytes(upTo: 256)))
                if setup.isIn, case .completed(let reply) = transfer, reply.count > Int(setup.length) {
                    fatalError("\(type(of: device)): a control reply longer than asked")
                }
            case .transferIn:
                let length =
                    input.flag() ? Int(input.integer(UInt16.self)) : Int(input.integer(UInt32.self) % (4 << 20))
                let endpoint = input.choice(16)
                // Bulk-Only's data and CSW fit what the host asks, as does what a device of the Mac's sent; an
                // interrupt endpoint's report or notification goes whole, and the controller keeps what the TD holds.
                if case .completed(let data) = device.transferIn(endpoint: endpoint, length: length),
                    data.count > length,
                    device is USBMassStorage || device is USBPassthroughDevice || device is USBVideoDevice
                {
                    fatalError("\(type(of: device)): an IN transfer longer than asked")
                }
            case .transferOut:
                let endpoint = input.choice(16)
                _ = device.transferOut(endpoint: endpoint, data: Data(input.bytes(upTo: 1024)))
            case .reset:
                device.reset()
            case .suspend:
                device.setSuspended(input.flag())
            case .host:
                host(&input)
            case .command:
                _ = device.transferOut(endpoint: 2, data: commandBlock(&input))
            }
            after()
        }
    }

    // A Command Block Wrapper (Bulk-Only 5.1) with a SCSI command of the input's.
    private static func commandBlock(_ input: inout FuzzInput) -> Data {
        var wrapper = Data("USBC".utf8)
        for value in [input.integer(UInt32.self), input.integer(UInt32.self)] {
            withUnsafeBytes(of: value.littleEndian) { wrapper.append(contentsOf: $0) }
        }
        let cdb = input.bytes(upTo: 16)
        wrapper.append(contentsOf: [input.byte(), 0, UInt8(max(1, cdb.count))])
        wrapper.append(contentsOf: cdb + [UInt8](repeating: 0, count: 16 - cdb.count))
        return wrapper
    }

    // MARK: - Seeds, as USBInputTests, USBHIDDeviceTests, USBSerialPortTests and USBMassStorageTests drive them

    struct Program {
        var program = FuzzProgram()

        mutating func operation(_ operation: Operation) {
            program.choice(operation.rawValue, of: Operation.allCases.count)
        }

        mutating func control(_ setup: USBSetup, _ data: [UInt8] = []) {
            operation(.control)
            program.integer(
                UInt64(setup.requestType) | UInt64(setup.request) << 8 | UInt64(setup.value) << 16
                    | UInt64(setup.index) << 32 | UInt64(setup.length) << 48)
            program.bytes(data)
        }

        mutating func transferIn(_ endpoint: Int, _ length: UInt16) {
            operation(.transferIn)
            program.flag(true)
            program.integer(length)
            program.choice(endpoint, of: 16)
        }

        mutating func transferOut(_ endpoint: Int, _ data: [UInt8]) {
            operation(.transferOut)
            program.choice(endpoint, of: 16)
            program.bytes(data)
        }

        mutating func command(_ cdb: [UInt8], expecting length: UInt32, out: Bool = false, tag: UInt32 = 1) {
            operation(.command)
            program.integer(tag)
            program.integer(length)
            program.bytes(cdb)
            program.byte(out ? 0x00 : 0x80)
        }

        mutating func describe(configurationLength: UInt16) {
            control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 18))
            control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: 9))
            control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: configurationLength))
            control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0300, length: 255))
            control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0302, length: 255))
            control(USBSetup(requestType: 0x00, request: 0x09, value: 1))
        }
    }

    static var hidSeeds: [FuzzSeed] {
        let reports: [[UInt8]] = [
            [0, 0, 0x04, 0, 0, 0, 0, 0], [1, 0, 0xEB, 0x3F, 0x1B, 0x00, 0xE2, 0x3C],
            [1, 1, 0x05, 0, 0xFE, 0xFF, 0x88, 0],
        ]
        var seeds = hidProfiles.indices.map { index in
            let keyboard = index == 0
            var hid = Program()
            hid.program.choice(index, of: hidProfiles.count)
            hid.describe(configurationLength: 34)
            hid.control(USBSetup(requestType: 0x81, request: 0x06, value: 0x2200, length: 255))
            hid.control(USBSetup(requestType: 0x21, request: 0x0A))
            hid.control(USBSetup(requestType: 0x21, request: 0x0B, value: 1))
            hid.operation(.host)
            hid.program.bytes(reports[index])
            hid.program.flag(true)
            hid.transferIn(1, 8)
            if keyboard { hid.control(USBSetup(requestType: 0x21, request: 0x09, value: 0x0200, length: 1), [0b10]) }
            hid.control(USBSetup(requestType: 0x00, request: 0x03, value: 1))
            hid.operation(.suspend)
            hid.program.flag(true)
            hid.operation(.host)
            hid.program.bytes([reports[index][0]] + [0, 0, 0, 0, 0, 0, 0])
            hid.program.flag(true)
            hid.operation(.suspend)
            hid.program.flag(false)
            hid.transferIn(1, 8)
            hid.control(USBSetup(requestType: 0xA1, request: 0x01, value: keyboard ? 0x0100 : 0x0101, length: 8))
            hid.control(USBSetup(requestType: 0x80, request: 0x00, length: 2))
            return FuzzSeed(hidProfiles[index].name, hid.program.bytes)
        }
        // GET_REPORT and SET_REPORT of every type, with known and unknown IDs and lengths, as USBHIDDeviceTests send
        // them (ADR-0113).
        var features = Program()
        features.program.choice(1, of: hidProfiles.count)
        features.describe(configurationLength: 34)
        for (value, data) in [
            (UInt16(0x0302), [UInt8(2), 5]), (0x0302, [2]), (0x0302, [2, 5, 0]), (0x0302, [5, 5]), (0x0303, [3, 5]),
            (0x0200, [1]), (0x0101, [1, 0, 0, 0, 0, 0, 0, 0]),
        ] {
            features.control(
                USBSetup(requestType: 0x21, request: 0x09, value: value, length: UInt16(data.count)), data)
        }
        for value: UInt16 in [0x0302, 0x0303, 0x0300, 0x0101, 0x0102, 0x0100, 0x0200, 0x0401] {
            features.control(USBSetup(requestType: 0xA1, request: 0x01, value: value, length: 8))
        }
        features.operation(.reset)
        features.control(USBSetup(requestType: 0xA1, request: 0x01, value: 0x0302, length: 2))
        seeds.append(FuzzSeed("feature-reports", features.program.bytes))
        return seeds
    }

    // A platform's CTAPHID_INIT through the OUT endpoint and SET_REPORT, and the key's answer read back.
    static var securityKeySeeds: [FuzzSeed] {
        var key = Program()
        key.describe(configurationLength: 41)
        key.control(USBSetup(requestType: 0x81, request: 0x06, value: 0x2200, length: 34))
        let initialize: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0x86, 0, 8, 1, 2, 3, 4, 5, 6, 7, 8]
        key.transferOut(1, initialize + [UInt8](repeating: 0, count: 64 - initialize.count))
        key.operation(.host)
        key.program.bytes([0xFF, 0xFF, 0xFF, 0xFF, 0x86, 0, 17] + [UInt8](repeating: 1, count: 57))
        key.transferIn(1, 64)
        key.control(
            USBSetup(requestType: 0x21, request: 0x09, value: 0x0200, length: 64),
            [0, 0, 0, 1, 0x90, 0, 1, 0x04] + [UInt8](repeating: 0, count: 56))
        key.operation(.reset)
        return [FuzzSeed("init", key.program.bytes)]
    }

    static var serialSeeds: [FuzzSeed] {
        var port = Program()
        port.describe(configurationLength: 75)
        port.control(USBSetup(requestType: 0x21, request: 0x20, length: 7), [0x00, 0xC2, 0x01, 0x00, 0, 0, 8])
        port.control(USBSetup(requestType: 0xA1, request: 0x21, length: 7))
        port.control(USBSetup(requestType: 0x21, request: 0x22, value: 1))
        port.operation(.host)
        port.program.choice(0, of: 3)
        port.transferIn(3, 16)
        port.operation(.host)
        port.program.choice(1, of: 3)
        port.program.bytes(Array("{\"id\":1}\n".utf8))
        port.transferOut(2, Array("{\"id\":1,\"result\":{}}\n".utf8))
        port.transferIn(1, 512)
        port.control(USBSetup(requestType: 0x21, request: 0x22, value: 0))
        port.operation(.host)
        port.program.choice(2, of: 3)
        port.transferIn(3, 16)
        return [FuzzSeed("agent-connection", port.program.bytes)]
    }

    static var storageSeeds: [FuzzSeed] {
        var ready = Program()
        ready.program.flag(true)
        ready.describe(configurationLength: 32)
        ready.control(USBSetup(requestType: 0xA1, request: 0xFE, length: 1))
        for tag in UInt32(1)...2 {
            ready.command([0x00, 0, 0, 0, 0, 0], expecting: 0, tag: tag)
            ready.transferIn(1, 13)
        }
        var reads = ready
        reads.command([0x12, 0, 0, 0, 36, 0], expecting: 36, tag: 3)
        reads.transferIn(1, 36)
        reads.transferIn(1, 13)
        reads.command([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0], expecting: 8, tag: 4)
        reads.transferIn(1, 8)
        reads.transferIn(1, 13)
        reads.command([0x28, 0, 0, 0, 0, 1, 0, 0, 2, 0], expecting: 4096, tag: 5)
        reads.transferIn(1, 4096)
        reads.transferIn(1, 13)
        reads.command([0x03, 0, 0, 0, 18, 0], expecting: 18, tag: 6)
        reads.transferIn(1, 18)
        reads.transferIn(1, 13)

        var modes = ready
        modes.command([0x5A, 0, 0x3F, 0, 0, 0, 0, 0, 255, 0], expecting: 255, tag: 3)
        modes.transferIn(1, 255)
        modes.transferIn(1, 13)
        let parameters = [UInt8](repeating: 0, count: 8) + [0x01, 0x0A, 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        modes.command([0x55, 0x10, 0, 0, 0, 0, 0, 0, 20, 0], expecting: 20, out: true, tag: 4)
        modes.transferOut(2, parameters)
        modes.transferIn(1, 13)
        modes.command([0x46, 0x02, 0, 0, 0, 0, 0, 0, 32, 0], expecting: 32, tag: 5)
        modes.transferIn(1, 32)
        modes.transferIn(1, 13)
        modes.command([0x4A, 0x01, 0, 0, 0x10, 0, 0, 0, 8, 0], expecting: 8, tag: 6)
        modes.transferIn(1, 8)
        modes.transferIn(1, 13)

        var invalid = ready
        invalid.transferOut(2, Array("USBC".utf8) + [UInt8](repeating: 0, count: 10))
        invalid.transferIn(1, 13)
        invalid.control(USBSetup(requestType: 0x21, request: 0xFF))
        invalid.control(USBSetup(requestType: 0x02, request: 0x01, index: 0x81))
        invalid.control(USBSetup(requestType: 0x02, request: 0x01, index: 0x02))
        invalid.command([0x00, 0, 0, 0, 0, 0], expecting: 0, tag: 9)
        invalid.transferIn(1, 13)

        // Empty, then a disc in, its lock, the person's eject as a request, the guest's eject, and a forced one.
        var discs = Program()
        discs.program.flag(false)
        discs.describe(configurationLength: 32)
        let lock: [UInt8] = [0x1E, 0, 0, 0, 1, 0]
        let events: [UInt8] = [0x4A, 0x01, 0, 0, 0x10, 0, 0, 0, 8, 0]
        let empty: [[UInt8]] = [[0x00, 0, 0, 0, 0, 0], [0x00, 0, 0, 0, 0, 0], [0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0]]
        for (tag, cdb) in empty.enumerated() {
            discs.command(cdb, expecting: cdb[0] == 0x25 ? 8 : 0, tag: UInt32(tag + 1))
            if cdb[0] == 0x25 { discs.transferIn(1, 8) }
            discs.transferIn(1, 13)
        }
        discs.operation(.host)
        discs.program.flag(true)
        discs.program.flag(false)
        discs.command(events, expecting: 8, tag: 4)
        discs.transferIn(1, 8)
        discs.transferIn(1, 13)
        discs.command([0x28, 0, 0, 0, 0, 1, 0, 0, 2, 0], expecting: 4096, tag: 5)
        discs.transferIn(1, 4096)
        discs.transferIn(1, 13)
        discs.command(lock, expecting: 0, tag: 6)
        discs.transferIn(1, 13)
        discs.operation(.host)
        discs.program.flag(false)
        discs.program.flag(false)
        discs.command(events, expecting: 8, tag: 7)
        discs.transferIn(1, 8)
        discs.transferIn(1, 13)
        discs.command([0x1B, 0, 0, 0, 0b10, 0], expecting: 0, tag: 8)
        discs.transferIn(1, 13)
        discs.command([0x1E, 0, 0, 0, 0, 0], expecting: 0, tag: 9)
        discs.transferIn(1, 13)
        discs.command([0x1B, 0, 0, 0, 0b10, 0], expecting: 0, tag: 10)
        discs.transferIn(1, 13)
        discs.operation(.host)
        discs.program.flag(true)
        discs.program.flag(true)
        discs.command(lock, expecting: 0, tag: 11)
        discs.transferIn(1, 13)
        discs.command([0x28, 0, 0, 0, 0, 1, 0, 0, 2, 0], expecting: 4096, tag: 12)
        discs.operation(.host)
        discs.program.flag(false)
        discs.program.flag(true)
        discs.transferIn(1, 4096)
        discs.transferIn(1, 13)

        return [
            FuzzSeed("inquiry-capacity-read", reads.program.bytes), FuzzSeed("mode-pages", modes.program.bytes),
            FuzzSeed("reset-recovery", invalid.program.bytes), FuzzSeed("disc-comes-and-goes", discs.program.bytes),
        ]
    }
}

// A disc for the child's lifetime: 2 MiB and 64 KiB of 2048-byte blocks that start with their number. Its file goes
// as soon as it is open, and each drive opens it again through /dev/fd, so a child that crashes leaves nothing. A small
// disc is its first 64 blocks.
enum FuzzDisc {
    static let blocks = 1056

    static let image: URL = {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-fuzz-disc-\(UUID().uuidString)")
        var contents = Data(count: blocks * OpticalDrive.blockSize)
        for block in 0..<blocks {
            contents[block * OpticalDrive.blockSize] = UInt8(truncatingIfNeeded: block)
        }
        guard (try? contents.write(to: url)) != nil else { fatalError("no disc image at \(url.path)") }
        let descriptor = open(url.path, O_RDONLY)
        unlink(url.path)
        guard descriptor >= 0 else { fatalError("no disc image at \(url.path)") }
        return URL(filePath: "/dev/fd/\(descriptor)")
    }()

    static func disc(large: Bool) -> OpticalDisc {
        let descriptor = open(image.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { fatalError("usb-storage: no disc image") }
        let size = UInt64(large ? blocks : 64) * UInt64(OpticalDrive.blockSize)
        return OpticalDisc(OpenedDisc(descriptor: descriptor, size: size, path: URL(filePath: "/fuzz.iso")))
    }
}

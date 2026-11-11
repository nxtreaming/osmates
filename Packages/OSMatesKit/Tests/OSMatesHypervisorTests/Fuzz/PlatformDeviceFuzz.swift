import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization

@testable import OSMatesHypervisor

// The engine's platform devices as a guest reaches them through the bus: `mmio` for PL011, PL031, both flash banks,
// the generic event device, the battery's registers, the TPM's physical presence region and the PCI host's ECAM and
// memory window; `fw-cfg` for fw_cfg's registers and DMA, with ramfb's and the generation counter's files.
enum PlatformDeviceFuzz {
    static let widths = [1, 2, 4, 8]

    static func width(_ input: inout FuzzInput) -> Int {
        widths[input.choice(widths.count)]
    }

    // MARK: - mmio

    // As the machine has them, with banks of two erase blocks.
    static let flashSize = 2 * Flash.blockSize

    // A function with a 32-bit and a 64-bit BAR, so that what the ECAM takes moves what the window decodes.
    final class BARFunction: PCIFunction, StatefulDevice, @unchecked Sendable {
        init() {
            super.init(
                vendor: 0x1AF4, device: 0x10FF, classCode: 0xFF_0000,
                bars: [0: BAR(size: 0x1000, is64Bit: false), 1: BAR(size: 0x4000, is64Bit: true)])
        }

        func capture() -> DeviceState {
            .hostBridge(capturedFunction())
        }

        func restore(_ saved: DeviceState) throws {
            guard case .hostBridge(let saved) = saved else { throw DeviceState.mismatch("a function", saved) }
            try restoreFunction(saved)
        }
    }

    final class Platform {
        let banks: [UnsafeMutableRawPointer]
        let uart: PL011
        let clock: PL031
        let code: Flash
        let variables: Flash
        let events: GenericEventDevice
        let supply: PowerSupply
        let presence: PhysicalPresence
        let function: BARFunction
        let host: PCIHost
        let bus: MMIOBus

        init(battery: HostBattery?, banks copied: [UnsafeMutableRawPointer]? = nil) {
            let banks = (0..<2).map { index in
                guard let bank = malloc(Int(flashSize)) else { fatalError("no memory for a flash bank") }
                if let copied {
                    bank.copyMemory(from: copied[index], byteCount: Int(flashSize))
                } else {
                    bank.initializeMemory(as: UInt8.self, repeating: 0xFF, count: Int(flashSize))
                }
                return bank
            }
            let uart = PL011(base: MemoryMap.uart) { _ in }
            let clock = PL031(base: MemoryMap.rtc, file: nil)
            let code = Flash(base: MemoryMap.codeFlash, memory: banks[0], size: flashSize, writable: false)
            let variables = Flash(base: MemoryMap.variablesFlash, memory: banks[1], size: flashSize, writable: true)
            let events = GenericEventDevice(line: { _ in }, isLineEnabled: { true })
            let supply = PowerSupply(battery: battery) { events.raise($0) }
            let presence = PhysicalPresence()
            let function = BARFunction()
            let host = PCIHost(devices: [1: function, 2: PCIRootPort(below: BARFunction(), interruptLine: { _ in })])
            self.banks = banks
            self.uart = uart
            self.clock = clock
            self.code = code
            self.variables = variables
            self.events = events
            self.supply = supply
            self.presence = presence
            self.function = function
            self.host = host
            bus = MMIOBus(
                devices: [
                    code, variables, uart, clock, host, PCIMemoryWindow(host: host), events, supply, presence,
                ])
        }

        deinit {
            for bank in banks { free(bank) }
        }

        // A machine restored from what this one saves: every device takes its own state back.
        func restored(battery: HostBattery?) -> Platform {
            let restored = Platform(battery: battery, banks: banks)
            let pairs: [(any StatefulDevice, any StatefulDevice)] = [
                (uart, restored.uart), (clock, restored.clock), (code, restored.code),
                (variables, restored.variables), (events, restored.events), (supply, restored.supply),
                (presence, restored.presence), (host, restored.host),
            ]
            for (device, copy) in pairs {
                do {
                    try copy.restore(try device.capture())
                } catch {
                    fatalError("mmio: a state the device saved did not restore: \(error)")
                }
            }
            return restored
        }

        // An address in a device's block, in a BAR the window decodes, or anywhere.
        func address(_ input: inout FuzzInput) -> UInt64 {
            switch input.choice(4) {
            case 0, 1:
                let device = bus.devices[input.choice(bus.devices.count)]
                let offset = input.flag() ? UInt64(input.integer(UInt16.self)) : UInt64(input.integer(UInt32.self))
                return device.base + offset % device.size
            case 2:
                let decoded = function.decodedBARs
                guard !decoded.isEmpty else { return MemoryMap.pciMemory }
                let bar = decoded[input.choice(decoded.count)]
                return bar.address &+ UInt64(input.integer(UInt16.self)) % bar.size
            default:
                return input.integer(UInt64.self)
            }
        }
    }

    enum PlatformOperation: Int, CaseIterable {
        case read, write, configuration, receive, raise, press, quiesce, battery, clock, reset, restore
    }

    static let batteries: [HostBattery?] = [
        nil, HostBattery(isPresent: true, isOnExternalPower: false, isCharging: false, charge: 80),
        HostBattery(
            isPresent: true, isOnExternalPower: true, isCharging: true, charge: 20, timeToFull: .seconds(3600)),
        HostBattery(isPresent: true, isOnExternalPower: false, isCharging: false, charge: 5, timeToEmpty: .seconds(1)),
    ]

    static let mmio = FuzzTarget(
        name: "mmio", maximumSize: 4096,
        words: [
            MemoryMap.uart, MemoryMap.rtc, MemoryMap.variablesFlash, MemoryMap.genericEvents, MemoryMap.powerSupply,
            MemoryMap.pciConfiguration, MemoryMap.pciMemory, MemoryMap.tpmPhysicalPresence, 0x8000, 0xFFFF_FFFF,
            0xE8, 0xD0, 0x20, 0x70, 0x90, 0xFF,
        ],
        seeds: mmioSeeds
    ) { bytes in
        var input = FuzzInput(bytes)
        var battery = batteries[input.choice(batteries.count)]
        var platform = Platform(battery: battery)
        while !input.isExhausted {
            switch PlatformOperation.allCases[input.choice(PlatformOperation.allCases.count)] {
            case .read:
                if let found = platform.bus.device(at: platform.address(&input)) {
                    _ = found.device.read(at: found.offset, width: width(&input))
                }
            case .write:
                let address = platform.address(&input)
                let value = input.flag() ? UInt64(input.byte()) : input.integer(UInt64.self)
                if let found = platform.bus.device(at: address) {
                    found.device.write(value, at: found.offset, width: width(&input))
                }
            case .configuration:
                // Bus 0's devices, any register: what firmware writes to assign the BARs and number the port's bus.
                let device = UInt64(input.choice(3))
                let register = UInt64(input.integer(UInt16.self) & 0xFFF)
                let offset = device << 15 | register
                if input.flag() {
                    platform.host.write(input.integer(UInt64.self), at: offset, width: width(&input))
                } else {
                    _ = platform.host.read(at: offset, width: width(&input))
                }
            case .receive:
                platform.uart.receive(input.bytes(upTo: 64))
            case .raise:
                platform.events.raise(GenericEventDevice.Events(rawValue: input.integer(UInt32.self)))
            case .press:
                platform.events.press()
            case .quiesce:
                if input.flag() { platform.events.quiesce() } else { platform.events.resume() }
            case .battery:
                battery = batteries[input.choice(batteries.count)]
                platform.supply.update(battery)
            case .clock:
                platform.clock.load(Int64(input.integer(Int32.self)))
            case .reset:
                platform.host.reset()
                platform.uart.reset()
                platform.variables.reset()
                platform.events.reset()
            case .restore:
                platform = platform.restored(battery: battery)
            }
        }
    }

    struct MMIOProgram {
        var program = FuzzProgram()

        init(battery: Int = 0) {
            program.choice(battery, of: batteries.count)
        }

        mutating func operation(_ operation: PlatformOperation) {
            program.choice(operation.rawValue, of: PlatformOperation.allCases.count)
        }

        // `device` is its index on the bus.
        mutating func at(_ device: Int, _ offset: UInt32) {
            program.choice(0, of: 4)
            program.choice(device, of: 9)
            program.flag(offset <= UInt16.max)
            if offset <= UInt16.max {
                program.integer(UInt16(offset))
            } else {
                program.integer(offset)
            }
        }

        mutating func read(_ device: Int, _ offset: UInt32, width: Int = 4) {
            operation(.read)
            at(device, offset)
            program.choice(widths.firstIndex(of: width) ?? 2, of: widths.count)
        }

        mutating func write(_ device: Int, _ offset: UInt32, _ value: UInt64, width: Int = 4) {
            operation(.write)
            at(device, offset)
            program.flag(false)
            program.integer(value)
            program.choice(widths.firstIndex(of: width) ?? 2, of: widths.count)
        }

        mutating func configuration(device: Int, _ register: UInt16, _ value: UInt64, width: Int = 4) {
            operation(.configuration)
            program.choice(device, of: 3)
            program.integer(register)
            program.flag(true)
            program.integer(value)
            program.choice(widths.firstIndex(of: width) ?? 2, of: widths.count)
        }
    }

    static var mmioSeeds: [FuzzSeed] {
        // EDK2's variable driver: a buffered program of two words, a block erase, a status read, back to read-array.
        var flash = MMIOProgram()
        flash.write(1, 0x100, 0xE8)
        flash.write(1, 0x100, 1)
        flash.write(1, 0x100, 0x1234_5678)
        flash.write(1, 0x104, 0x9ABC_DEF0)
        flash.write(1, 0x100, 0xD0)
        flash.read(1, 0x100)
        flash.write(1, 0x4_0000, 0x20)
        flash.write(1, 0x4_0000, 0xD0)
        flash.write(1, 0, 0x90)
        flash.read(1, 0)
        flash.write(1, 0, 0xFF)
        flash.read(1, 0x100, width: 8)
        flash.operation(.restore)

        // The console's registers as Linux's amba-pl011 sets them, a byte out and two in, and the clock.
        var console = MMIOProgram()
        console.write(2, 0x030, 0x301)
        console.write(2, 0x038, 0x50)
        console.write(2, 0x000, 0x41)
        console.operation(.receive)
        console.program.bytes([0x6F, 0x6B])
        console.read(2, 0x018)
        console.read(2, 0x040)
        console.read(2, 0x000)
        console.read(2, 0xFE0)
        console.read(3, 0x000)
        console.write(3, 0x008, 0x6500_0000)
        console.read(3, 0x00C)
        console.operation(.restore)

        // The firmware's PCI enumeration: sizes and addresses of both BARs, memory decoding on, then the window.
        var pci = MMIOProgram()
        pci.configuration(device: 1, 0x10, 0xFFFF_FFFF)
        pci.configuration(device: 1, 0x10, 0x1000_0000)
        pci.configuration(device: 1, 0x14, 0xFFFF_FFFF)
        pci.configuration(device: 1, 0x18, 0xFFFF_FFFF)
        pci.configuration(device: 1, 0x14, 0x1001_0000)
        pci.configuration(device: 1, 0x18, 0)
        pci.configuration(device: 1, 0x04, 0b110, width: 2)
        pci.operation(.read)
        pci.program.choice(2, of: 4)
        pci.program.choice(0, of: 2)
        pci.program.integer(UInt16(0x10))
        pci.program.choice(2, of: widths.count)
        pci.operation(.reset)
        pci.operation(.restore)

        // The battery's and the event device's registers through a change of the Mac's battery, with the physical
        // presence region.
        var power = MMIOProgram(battery: 1)
        power.operation(.battery)
        power.program.choice(2, of: batteries.count)
        power.read(6, 0)
        power.read(7, 0x00)
        power.read(7, 0x04)
        power.read(7, 0x10)
        power.operation(.quiesce)
        power.program.flag(true)
        power.operation(.press)
        power.operation(.quiesce)
        power.program.flag(false)
        power.read(6, 0)
        power.write(8, 0x100, 0x0102_0304_0506_0708, width: 8)
        power.read(8, 0x3FC, width: 8)
        power.operation(.restore)

        return [
            FuzzSeed("flash", flash.program.bytes), FuzzSeed("console-and-clock", console.program.bytes),
            FuzzSeed("pci-enumeration", pci.program.bytes), FuzzSeed("battery-and-events", power.program.bytes),
        ]
    }

    // MARK: - fw-cfg

    static let configurationRAM = 0x1_0000
    static let selectors: [UInt16] = [0x0000, 0x0001, 0x0019, 0x0020, 0x0021, 0x0022, 0x0023, 0x0024, 0xFFFF]

    enum ConfigurationOperation: Int, CaseIterable {
        case select, data, register, dma, poke, display, reset, restore
    }

    // DMA control bits (docs/specs/fw_cfg.rst).
    enum Control {
        static let read: UInt32 = 0x02
        static let skip: UInt32 = 0x04
        static let select: UInt32 = 0x08
        static let write: UInt32 = 0x10
        static let kinds: [UInt32] = [read, write, skip, select | read, select | write, select | skip, select]
    }

    final class Configuration {
        static let generation = MachineGeneration(value: UUID(), volume: nil)
        let ram: FuzzRAM
        let ramfb: Ramfb
        let counter: GenerationCounter
        let files: [FirmwareConfiguration.File]
        var device: FirmwareConfiguration

        init() {
            let ram = FuzzRAM(size: configurationRAM)
            let ramfb = Ramfb(memory: ram.memory)
            let counter = GenerationCounter(memory: ram.memory, generation: Self.generation)
            let files =
                [ramfb.file] + counter.files + [
                    FirmwareConfiguration.File(name: "etc/table", data: Data((0..<300).map { UInt8($0 & 0xFF) })),
                    FirmwareConfiguration.File(name: "etc/empty", data: Data()),
                ]
            self.ram = ram
            self.ramfb = ramfb
            self.counter = counter
            self.files = files
            device = FirmwareConfiguration(base: MemoryMap.firmwareConfiguration, memory: ram.memory, files: files)
        }

        // The signature's, the features', the directory's, and each file's size.
        func size(of selector: UInt16) -> Int {
            switch selector {
            case 0x0000, 0x0001: 4
            case 0x0019: 4 + 64 * files.count
            case 0x0020..<0x0020 + UInt16(files.count): files[Int(selector - 0x0020)].data.count
            default: 0
            }
        }

        // The data register reads and DMA move the offset only through what the item holds, as QEMU's do.
        func checkOffset() {
            guard case .firmwareConfiguration(let saved) = device.capture() else { return }
            guard saved.offset <= size(of: saved.selector) else {
                fatalError("fw-cfg: the offset \(saved.offset) passed the end of item \(saved.selector)")
            }
        }

        func dma(_ input: inout FuzzInput) {
            let request = ram.address(&input)
            let control =
                input.flag()
                ? Control.kinds[input.choice(Control.kinds.count)] | UInt32(selectors[input.choice(selectors.count)])
                    << 16
                : input.integer(UInt32.self)
            let length: UInt32
            switch input.choice(3) {
            case 0: length = UInt32(input.byte())
            case 1: length = UInt32(input.integer(UInt16.self))
            default: length = input.integer(UInt32.self)
            }
            let target = ram.address(&input)
            var bytes: [UInt8] = []
            for field in [
                control, length, UInt32(truncatingIfNeeded: target >> 32), UInt32(truncatingIfNeeded: target),
            ] {
                bytes += withUnsafeBytes(of: field.bigEndian, Array.init)
            }
            ram.memory.write(Data(bytes), at: request)
            let before = ram.bytes
            if input.flag() {
                device.write(request.byteSwapped, at: 0x10, width: 8)
            } else {
                device.write(UInt64(UInt32(truncatingIfNeeded: request >> 32).byteSwapped), at: 0x10, width: 4)
                device.write(UInt64(UInt32(truncatingIfNeeded: request).byteSwapped), at: 0x14, width: 4)
            }
            checkWrites(before: before, request: request, target: target, length: UInt64(length))
        }

        // A transfer writes guest memory only in its range and its control word, and the generation counter its value.
        private func checkWrites(before: [UInt8], request: UInt64, target: UInt64, length: UInt64) {
            let size = UInt64(ram.size)
            func offsets(_ start: UInt64, _ count: UInt64) -> Range<Int>? {
                guard start >= FuzzRAM.base else { return nil }
                let lower = start - FuzzRAM.base
                guard lower < size else { return nil }
                return Int(lower)..<Int(lower + min(count, size - lower))
            }
            let allowed = [
                offsets(target, length), offsets(request, 4),
                counter.saved.address.flatMap { offsets($0, UInt64(GenerationCounter.valueSize)) },
            ].compactMap(\.self).sorted { $0.lowerBound < $1.lowerBound }
            var position = 0
            before.withUnsafeBytes { before in
                guard let old = before.baseAddress else { return }
                for range in allowed + [ram.size..<ram.size] {
                    if range.lowerBound > position,
                        memcmp(old + position, ram.memory.pointer + position, range.lowerBound - position) != 0
                    {
                        fatalError("fw-cfg: a transfer wrote guest memory outside its range")
                    }
                    position = max(position, range.upperBound)
                }
            }
        }
    }

    static let firmwareConfiguration = FuzzTarget(
        name: "fw-cfg", maximumSize: 4096,
        words: FuzzRAM.words(size: configurationRAM) + [
            0x28, 0x0020, 0x0019, 0x3432_5258, 0xFFFF_FFFF, 0x1_0000_0000, UInt64(Ramfb.configurationSize),
        ],
        seeds: configurationSeeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let machine = Configuration()
        while !input.isExhausted {
            switch ConfigurationOperation.allCases[input.choice(ConfigurationOperation.allCases.count)] {
            case .select:
                let selector = input.flag() ? selectors[input.choice(selectors.count)] : input.integer(UInt16.self)
                machine.device.write(UInt64(selector.byteSwapped), at: 0x08, width: 2)
            case .data:
                _ = machine.device.read(at: 0, width: width(&input))
            case .register:
                let offset = UInt64(input.byte()) % machine.device.size
                if input.flag() {
                    machine.device.write(input.integer(UInt64.self), at: offset, width: width(&input))
                } else {
                    _ = machine.device.read(at: offset, width: width(&input))
                }
            case .dma:
                machine.dma(&input)
            case .poke:
                machine.ram.poke(&input)
            case .display:
                _ = machine.ramfb.image()
                _ = machine.ramfb.withPixels { $0.count }
            case .reset:
                machine.device.reset()
                machine.ramfb.reset()
                machine.counter.reset()
            case .restore:
                let restored = FirmwareConfiguration(
                    base: MemoryMap.firmwareConfiguration, memory: machine.ram.memory, files: machine.files)
                do {
                    try restored.restore(machine.device.capture())
                } catch {
                    fatalError("fw-cfg: a state the device saved did not restore: \(error)")
                }
                machine.device = restored
            }
            machine.checkOffset()
        }
    }

    struct ConfigurationProgram {
        var program = FuzzProgram()

        mutating func operation(_ operation: ConfigurationOperation) {
            program.choice(operation.rawValue, of: ConfigurationOperation.allCases.count)
        }

        mutating func select(_ selector: UInt16) {
            operation(.select)
            program.flag(true)
            program.choice(selectors.firstIndex(of: selector) ?? 0, of: selectors.count)
        }

        mutating func data(width: Int = 1) {
            operation(.data)
            program.choice(widths.firstIndex(of: width) ?? 0, of: widths.count)
        }

        mutating func poke(_ offset: UInt64, _ bytes: [UInt8]) {
            operation(.poke)
            program.poke(offset, bytes)
        }

        // A request at `request` of a kind of Control.kinds with a selector, `length` bytes at `target`, both offsets
        // in RAM.
        mutating func dma(request: UInt64, kind: UInt32, selector: UInt16, length: UInt16, target: UInt64) {
            operation(.dma)
            program.address(FuzzRAM.base + request)
            program.flag(true)
            program.choice(Control.kinds.firstIndex(of: kind) ?? 0, of: Control.kinds.count)
            program.choice(selectors.firstIndex(of: selector) ?? 0, of: selectors.count)
            program.choice(1, of: 3)
            program.integer(length)
            program.address(FuzzRAM.base + target)
            program.flag(true)
        }
    }

    static func bigEndian(_ fields: [UInt32]) -> [UInt8] {
        fields.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) }
    }

    static var configurationSeeds: [FuzzSeed] {
        // EDK2's QemuFwCfgLib: the signature and features by the data register, the directory by DMA, a file by DMA.
        var firmware = ConfigurationProgram()
        firmware.select(0x0000)
        for _ in 0..<4 { firmware.data() }
        firmware.select(0x0001)
        firmware.data(width: 4)
        firmware.dma(request: 0x100, kind: Control.select | Control.read, selector: 0x0019, length: 4, target: 0x200)
        firmware.dma(request: 0x100, kind: Control.read, selector: 0x0019, length: 320, target: 0x204)
        firmware.dma(request: 0x100, kind: Control.select | Control.read, selector: 0x0023, length: 300, target: 0x400)
        firmware.dma(request: 0x100, kind: Control.select | Control.skip, selector: 0x0023, length: 100, target: 0)
        firmware.dma(request: 0x100, kind: Control.read, selector: 0x0023, length: 4096, target: 0x800)
        firmware.operation(.restore)

        // EDK2's QemuRamfbDxe: the mode in RAM, written to etc/ramfb by DMA, then the picture.
        var ramfb = ConfigurationProgram()
        ramfb.poke(0x2000, bigEndian([0, 0x4000_4000, 0x3432_5258, 0, 64, 32, 256]))
        ramfb.dma(request: 0x100, kind: Control.select | Control.write, selector: 0x0020, length: 28, target: 0x2000)
        ramfb.operation(.display)
        ramfb.dma(request: 0x100, kind: Control.select | Control.write, selector: 0x0020, length: 64, target: 0x2000)
        ramfb.operation(.restore)
        ramfb.operation(.display)

        // The table loader's WRITE_POINTER: the generation value's address into etc/vmgenid_addr, then a reset.
        var generation = ConfigurationProgram()
        generation.poke(0x3000, [0x00, 0x50, 0x00, 0x40, 0, 0, 0, 0])
        generation.dma(
            request: 0x100, kind: Control.select | Control.write, selector: 0x0022, length: 8, target: 0x3000)
        generation.operation(.restore)
        generation.operation(.reset)
        generation.dma(
            request: 0x100, kind: Control.select | Control.read, selector: 0x0021, length: 0x2000, target: 0x4000)

        return [
            FuzzSeed("firmware", firmware.program.bytes), FuzzSeed("ramfb", ramfb.program.bytes),
            FuzzSeed("generation", generation.program.bytes),
        ]
    }
}

extension FuzzRAM {
    // RAM as it is now, to compare with after a device's work.
    var bytes: [UInt8] {
        [UInt8](UnsafeRawBufferPointer(start: memory.pointer, count: size))
    }
}

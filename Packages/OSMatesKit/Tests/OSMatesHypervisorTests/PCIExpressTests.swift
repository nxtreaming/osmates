import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The root port above the USB controller of a Linux machine, and D3hot and PME of a PCI function (ADR-0178).
@Suite struct PCIExpressTests {
    // A function with a BAR, MSI-X and the Power Management capability, which records its messages.
    final class PowerFunction: PCIFunction, StatefulDevice, @unchecked Sendable {
        final class Messages: Sendable {
            let data = Mutex<[UInt32]>([])
        }

        let messages: Messages

        init() {
            let messages = Messages()
            self.messages = messages
            super.init(
                vendor: 0x1B36, device: 0x000D, classCode: 0x0C_0330, bars: [0: BAR(size: 0x4000, is64Bit: true)],
                messageTable: MessageTable(bar: 0, table: 0x3000, pending: 0x3800, vectors: 1),
                capabilities: [.express(rootPort: false), .powerManagement],
                sendMessage: { _, data in messages.data.withLock { $0.append(data) } })
        }

        var sent: [UInt32] { messages.data.withLock { $0 } }

        func capture() -> DeviceState {
            .hostBridge(capturedFunction())
        }

        func restore(_ state: DeviceState) throws {
            guard case .hostBridge(let saved) = state else { throw DeviceState.mismatch("a test function", state) }
            try restoreFunction(saved)
        }
    }

    final class Line: Sendable {
        let level = Mutex(false)
    }

    let below = PowerFunction()
    let line = Line()
    let port: PCIRootPort
    let host: PCIHost
    static let portHeader: UInt64 = 1 << 15
    static let belowHeader: UInt64 = 1 << 20

    init() {
        let line = line
        port = PCIRootPort(below: below, interruptLine: { level in line.level.withLock { $0 = level } })
        host = PCIHost(devices: [1: port])
    }

    var express: UInt64 { UInt64(port.capabilityOffsets[1]) }
    var powerManagement: Int { below.powerManagement ?? 0 }

    // The capabilities from the header's pointer on, as ID and offset.
    func capabilities(at header: UInt64) -> [(id: UInt64, offset: UInt64)] {
        var found: [(UInt64, UInt64)] = []
        var next = host.read(at: header + 0x34, width: 1)
        while next != 0, found.count < 16 {
            found.append((host.read(at: header + next, width: 1), next))
            next = host.read(at: header + next + 1, width: 1)
        }
        return found
    }

    // Bus 1 below the port, as the firmware numbers it.
    func numberTheBus() {
        host.write(0x01_0100, at: Self.portHeader + 0x18, width: 4)
    }

    func rootStatus() -> UInt64 {
        host.read(at: Self.portHeader + express + 0x20, width: 4)
    }

    // MARK: - The port

    @Test func describesARootPortWithOSMatesSubsystem() {
        #expect(host.read(at: Self.portHeader, width: 4) == 0x000C_1B36)
        #expect(host.read(at: Self.portHeader + 0x08, width: 4) >> 8 == 0x06_0400)
        #expect(host.read(at: Self.portHeader + 0x0E, width: 1) == 1, "a type 1 header")
        #expect(host.read(at: Self.portHeader + 0x3D, width: 1) == 1, "INTA")
        let found = capabilities(at: Self.portHeader)
        #expect(found.map(\.id) == [0x0D, 0x10])
        let subsystem = found[0].offset
        #expect(host.read(at: Self.portHeader + subsystem + 4, width: 4) == 0x1101_1AF4)
        let express = found[1].offset
        #expect(host.read(at: Self.portHeader + express + 2, width: 2) == 0x0042, "version 2, a Root Port, no slot")
        #expect(host.read(at: Self.portHeader + express + 0x12, width: 2) & 1 << 13 != 0, "its link is up")
        #expect(host.read(at: Self.portHeader + 0x1C, width: 2) == 0, "no I/O window")
        host.write(0xFFFF_FFFF, at: Self.portHeader + 0x24, width: 4)
        #expect(host.read(at: Self.portHeader + 0x24, width: 4) == 0, "no prefetchable window")
        host.write(0xFFFF_FFFF, at: Self.portHeader + 0x20, width: 4)
        #expect(host.read(at: Self.portHeader + 0x20, width: 4) == 0xFFF0_FFF0, "the memory window's bits 31:20")
    }

    @Test func showsTheFunctionBelowOnItsSecondaryBus() {
        #expect(host.read(at: Self.belowHeader, width: 4) == 0xFFFF_FFFF, "no bus 1 before it is numbered")
        numberTheBus()
        #expect(host.read(at: Self.portHeader + 0x18, width: 4) == 0x01_0100)
        #expect(host.read(at: Self.belowHeader, width: 4) == 0x000D_1B36)
        #expect(host.read(at: Self.belowHeader | 1 << 15, width: 4) == 0xFFFF_FFFF, "device 0 alone")
        #expect(host.read(at: Self.belowHeader | 1 << 12, width: 4) == 0xFFFF_FFFF, "function 0 alone")
        #expect(host.read(at: 2 << 20, width: 4) == 0xFFFF_FFFF)
        host.write(0b10, at: Self.belowHeader + 0x04, width: 2)
        #expect(below.memoryEnabled, "configuration writes reach it")
        let express = capabilities(at: Self.belowHeader).map(\.id)
        #expect(express == [0x11, 0x10, 0x01], "MSI-X, PCI Express and Power Management")
        #expect(host.read(at: Self.belowHeader + capabilities(at: Self.belowHeader)[1].offset + 2, width: 2) == 0x0002)
    }

    // The function's BAR decodes only where the port forwards memory.
    @Test func decodesTheBARBelowInsideThePortsWindow() {
        numberTheBus()
        let address = MemoryMap.pciMemory + 0x10_0000
        host.write(address, at: Self.belowHeader + 0x10, width: 4)
        host.write(0, at: Self.belowHeader + 0x14, width: 4)
        host.write(0b110, at: Self.belowHeader + 0x04, width: 2)
        #expect(host.target(address) == nil, "the port forwards nothing yet")
        let window = UInt64(address >> 16) | UInt64(address >> 16) << 16
        host.write(window, at: Self.portHeader + 0x20, width: 4)
        #expect(host.target(address) == nil, "the port's memory decoding is off")
        host.write(0b110, at: Self.portHeader + 0x04, width: 2)
        #expect(host.target(address)?.0 === below)
        host.write(window + 0x10, at: Self.portHeader + 0x20, width: 4)
        #expect(host.target(address) == nil, "the window starts past the BAR")

        host.write(0xFFFF_FFFF, at: Self.belowHeader + 0x10, width: 4)
        host.write(0xFFFF_FFFF, at: Self.belowHeader + 0x14, width: 4)
        host.write(0xFFF0_0000, at: Self.portHeader + 0x20, width: 4)
        #expect(host.target(0xFFFF_FFFF_FFFF_C000) == nil, "a BAR that ends past the address space")
    }

    // MARK: - PME

    // PCI Express Base 4.0, 6.1.6 and 7.5.3.14.
    @Test func takesPMEsIntoRootStatusAndInterrupts() {
        numberTheBus()
        let pm = UInt64(powerManagement)
        host.write(1 << 8, at: Self.belowHeader + pm + 4, width: 2)
        #expect(below.signalPowerEvent())
        #expect(rootStatus() == 1 << 16 | 0x0100)
        #expect(!line.level.withLock { $0 }, "PME Interrupt Enable is off")
        host.write(1 << 3, at: Self.portHeader + express + 0x1C, width: 2)
        #expect(line.level.withLock { $0 })

        host.write(1 << 15 | 1 << 8, at: Self.belowHeader + pm + 4, width: 2)
        #expect(below.signalPowerEvent())
        #expect(rootStatus() == 1 << 17 | 1 << 16 | 0x0100, "PME Pending")
        host.write(1 << 16, at: Self.portHeader + express + 0x20, width: 4)
        #expect(rootStatus() == 1 << 16 | 0x0100, "the request that waited")
        #expect(line.level.withLock { $0 })
        host.write(1 << 10, at: Self.portHeader + 0x04, width: 2)
        #expect(!line.level.withLock { $0 }, "INTx Disable")
        host.write(0, at: Self.portHeader + 0x04, width: 2)
        #expect(line.level.withLock { $0 })
        host.write(1 << 16, at: Self.portHeader + express + 0x20, width: 4)
        #expect(rootStatus() == 0)
        #expect(!line.level.withLock { $0 })
    }

    @Test func resetsTheFunctionBelowOnASecondaryBusReset() {
        numberTheBus()
        host.write(0b110, at: Self.belowHeader + 0x04, width: 2)
        host.write(1 << 6, at: Self.portHeader + 0x3E, width: 2)
        #expect(!below.memoryEnabled)
        host.write(0, at: Self.portHeader + 0x3E, width: 2)
        #expect(host.read(at: Self.belowHeader, width: 4) == 0x000D_1B36, "the port keeps its bus numbers")
    }

    @Test func savesAHeldPMEAndTheFunctionBelow() throws {
        numberTheBus()
        host.write(1 << 8, at: Self.belowHeader + UInt64(powerManagement) + 4, width: 2)
        host.write(1 << 3, at: Self.portHeader + express + 0x1C, width: 2)
        _ = below.signalPowerEvent()
        let saved = try port.capture()

        let line = Line()
        let other = PowerFunction()
        let restored = PCIRootPort(below: other, interruptLine: { level in line.level.withLock { $0 = level } })
        try restored.restore(saved)
        #expect(try restored.capture() == saved)
        #expect(line.level.withLock { $0 }, "the line is driven again")
        #expect(other.powerEventEnabled)

        guard case .rootPort(var edited) = saved else { return }
        edited.requester = nil
        edited.pending = 0x0100
        #expect(throws: HypervisorError.self) { try restored.restore(.rootPort(edited)) }
    }

    // MARK: - Power states

    @Test func takesOnlyThePowerStatesItHas() throws {
        let pm = powerManagement
        for state: UInt64 in [1, 2] {
            below.writeConfiguration(state, at: pm + 4, width: 2)
            #expect(below.powerState == .d0)
        }
        below.writeConfiguration(3, at: pm + 4, width: 2)
        #expect(below.powerState == .d3hot)
        below.writeConfiguration(2, at: pm + 4, width: 2)
        #expect(below.powerState == .d3hot)
        #expect(below.readConfiguration(at: pm + 2, width: 2) == 0b01001 << 11 | 0b011, "PME from D0 and D3hot")

        guard case .hostBridge(var saved) = below.capture() else { return }
        saved.configuration[pm + 4] = 1 << 3 | 0b10
        #expect(throws: HypervisorError.self) { try PowerFunction().restore(.hostBridge(saved)) }
    }

    // In D3hot a function decodes no memory and sends no message; one that came meanwhile goes in D0.
    @Test func holdsMessagesAndMemoryInD3hot() {
        let pm = powerManagement
        below.writeConfiguration(MemoryMap.pciMemory, at: 0x10, width: 4)
        below.writeConfiguration(0b110, at: 0x04, width: 2)
        below.writeConfiguration(0x80, at: 0x43, width: 1)
        #expect(below.writeMessageTable(0, 0, at: 0x300C, width: 4))
        #expect(below.decodedBARs.count == 1)
        below.writeConfiguration(3, at: pm + 4, width: 2)
        #expect(below.decodedBARs.isEmpty)
        #expect(below.signal(vector: 0))
        #expect(below.sent.isEmpty)
        below.writeConfiguration(0, at: pm + 4, width: 2)
        #expect(below.sent.count == 1)
        #expect(below.decodedBARs.count == 1, "No_Soft_Reset: what the driver set stays")
    }

    @Test func clearsPMEStatusByWritingOneAndAtAReset() {
        let pm = powerManagement
        #expect(!below.signalPowerEvent(), "PME_En is off, so no message")
        #expect(below.readConfiguration(at: pm + 5, width: 1) == 0x80, "but the status goes up")
        below.writeConfiguration(0, at: pm + 5, width: 1)
        #expect(below.readConfiguration(at: pm + 5, width: 1) == 0x80, "a 0 leaves it")
        below.writeConfiguration(0x81, at: pm + 5, width: 1)
        #expect(below.readConfiguration(at: pm + 5, width: 1) == 0x01)
        _ = below.signalPowerEvent()
        below.reset()
        #expect(below.readConfiguration(at: pm + 4, width: 2) == 1 << 3, "no aux power: a reset clears PME")
    }

    // Two functions on one line: it stays asserted while either asserts it.
    @Test func sharesALegacyLine() {
        let levels = Mutex<[UInt32: Bool]>([:])
        let lines = PCILegacyLines { line, level in levels.withLock { $0[line] = level } }
        let port = lines.line(forSlot: 1)
        let below = lines.line(forSlot: 1, below: true)
        let other = lines.line(forSlot: 5)
        let line = PCIInterrupts.line(forSlot: 1)
        port(true)
        below(false)
        #expect(levels.withLock { $0[line] } == true)
        other(true)
        port(false)
        #expect(levels.withLock { $0[line] } == true, "slot 5 swizzles onto the same line")
        other(false)
        #expect(levels.withLock { $0[line] } == false)
    }
}

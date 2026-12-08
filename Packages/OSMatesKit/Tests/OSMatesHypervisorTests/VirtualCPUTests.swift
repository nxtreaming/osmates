import Foundation
import Hypervisor
import OSMatesDomain
import OSMatesGPU
import Testing

@testable import OSMatesHypervisor

@Suite(.timeLimit(.minutes(1))) struct VirtualCPUTests {
    final class Machine: MachineContext, @unchecked Sendable {
        var cpus: [VirtualCPU] = []
        let bus = MMIOBus(devices: [])
        let hostVisible: HostVisibleRegion? = nil
        let framebuffer: HostVisibleRegion? = nil
        let gate = MachineGate()
        let resets = 0

        func cpu(withAffinity mpidr: UInt64) -> VirtualCPU? { nil }
        func powerOff() {}
        func reset() {}
        func fail(_ reason: String) {}
    }

    // Set on the thread that answers before it signals.
    final class Answer: @unchecked Sendable {
        var result: Result<String, any Error>?
    }

    static func onThread(named name: String, _ body: @escaping @Sendable () -> Void) -> DispatchSemaphore {
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            body()
            done.signal()
        }
        thread.name = name
        thread.start()
        return done
    }

    // Work for the vCPU, posted from a thread of its own, which names the thread that ran it.
    static func post(to cpu: VirtualCPU, _ answer: Answer) -> DispatchSemaphore {
        onThread(named: "poster") { answer.result = Result { try cpu.perform { Thread.current.name ?? "" } } }
    }

    // A machine holds its vCPUs, and a window kept after its stop must not keep its guest memory (ADR-0048).
    @Test func aStoppedMachineGoesWithItsVCPUs() {
        var machine: Machine? = Machine()
        weak let released = machine
        if let machine {
            machine.cpus = (0..<2).map {
                VirtualCPU(index: $0, processorID: nil, machine: machine, macOS: .everyFeature)
            }
        }

        machine = nil

        #expect(released == nil)
    }

    // ADR-0064: Hypervisor.framework reads and writes a vCPU's registers only on its own thread.
    @Test func runsWorkOnItsThreadWhileItWaitsToPowerOn() throws {
        let machine = Machine()
        let cpu = VirtualCPU(index: 0, processorID: nil, machine: machine, macOS: .everyFeature)
        let ended = Self.onThread(named: "vCPU 0") { cpu.run() }
        let answer = Answer()

        #expect(Self.post(to: cpu, answer).wait(timeout: .now() + 10) == .success)
        #expect(try answer.result?.get() == "vCPU 0")

        machine.gate.stop()
        cpu.wake()
        #expect(ended.wait(timeout: .now() + 10) == .success)
        #expect(throws: HypervisorError.cpuStopped(0)) { try cpu.perform { 0 } }
    }

    // A vCPU held out of the guest serves its mail at the gate, and enters once the hold ends.
    @Test func runsWorkOnItsThreadWhileTheGateHoldsIt() throws {
        let machine = Machine()
        machine.gate.holdForSnapshot([])
        let cpu = VirtualCPU(index: 1, processorID: nil, machine: machine, macOS: .everyFeature)
        let entered = Self.onThread(named: "vCPU 1") { _ = machine.gate.enter(serving: cpu) }
        let answer = Answer()

        #expect(Self.post(to: cpu, answer).wait(timeout: .now() + 10) == .success)
        #expect(try answer.result?.get() == "vCPU 1")
        #expect(entered.wait(timeout: .now() + 0.05) == .timedOut, "still held")

        machine.gate.releaseSnapshot()
        #expect(entered.wait(timeout: .now() + 10) == .success)
        machine.gate.leave()
    }

    // ADR-0076: from the moment the gate holds a vCPU to the hold's end, the vCPU is idle; the framework's count, read
    // as the hold begins, stays as it was.
    @Test func countsTheTimeTheGateHoldsItAsIdle() throws {
        let machine = Machine()
        machine.gate.holdForSnapshot([])
        let cpu = VirtualCPU(index: 1, processorID: nil, machine: machine, macOS: .everyFeature) { _, time in
            time.pointee = 7
            return hv_return_t(HV_SUCCESS)
        }
        let before = mach_absolute_time()
        let entered = Self.onThread(named: "vCPU 1") { _ = machine.gate.enter(serving: cpu) }
        let deadline = Date.now.addingTimeInterval(10)
        while cpu.sample(at: mach_absolute_time()) == nil, Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        let seen = mach_absolute_time()
        Thread.sleep(forTimeInterval: 0.02)

        let now = mach_absolute_time()
        let held = try #require(cpu.sample(at: now), "held")
        #expect(held.at == now)
        #expect((now - seen...now - before).contains(held.idle - 7), "\(held)")

        machine.gate.releaseSnapshot()
        #expect(entered.wait(timeout: .now() + 10) == .success)
        let after = mach_absolute_time()
        let released = try #require(cpu.sample(at: after))
        #expect((now...after).contains(released.at), "dated at the release")
        #expect(released.idle - held.idle == released.at - held.at)
        #expect(cpu.sample(at: after + 1000) == released)
        machine.gate.leave()
    }

    @Test func failsWorkLeftWhenItsThreadEnds() throws {
        let machine = Machine()
        machine.gate.stop()
        let cpu = VirtualCPU(index: 2, processorID: nil, machine: machine, macOS: .everyFeature)
        let answer = Answer()
        let answered = Self.post(to: cpu, answer)
        let deadline = Date.now.addingTimeInterval(10)
        while !cpu.hasMail, Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }

        let ended = Self.onThread(named: "vCPU 2") { cpu.run() }

        #expect(ended.wait(timeout: .now() + 10) == .success)
        #expect(answered.wait(timeout: .now() + 10) == .success)
        #expect(throws: HypervisorError.cpuStopped(2)) { try answer.result?.get() }
    }

    // ADR-0096: vCPU 0 logs the machine's MIDR_EL1 only where the framework gave another, or did not take it.
    @Test func notesTheMachinesProcessorID() throws {
        #expect(
            VirtualCPU.processorIDNote(
                given: 0x610F_0000, wanted: 0x610F_0000, result: hv_return_t(HV_SUCCESS), readBack: 0x610F_0000) == nil)

        let kept = try #require(
            VirtualCPU.processorIDNote(
                given: 0x610F_0000, wanted: 0x610F_0001, result: hv_return_t(HV_SUCCESS), readBack: 0x610F_0001))
        #expect(kept.type == .info)
        #expect(
            kept.message == "Hypervisor.framework gives MIDR_EL1 0x610f0000; the machine keeps 0x610f0001 (ADR-0096).")

        let refused = try #require(
            VirtualCPU.processorIDNote(
                given: 0x610F_0000, wanted: 0x610F_0001, result: hv_return_t(truncatingIfNeeded: HV_DENIED),
                readBack: 0x610F_0000))
        #expect(refused.type == .error)
        #expect(
            refused.message
                == "Hypervisor.framework did not take the machine's MIDR_EL1 0x610f0001 "
                + "(fae94007): its guest reads this Mac's "
                + "0x610f0000, and SMBIOS still names 0x610f0001 (ADR-0096).")
    }

    // The trap log that shows no PMU register reaches the engine while Windows boots (ADR-0096 decision 8).
    @Test func namesTrappedRegisters() {
        // EC 0x18 with IL, then Op0, Op2, Op1, CRn, Rt, CRm and the direction (ARM DDI 0487, ESR_EL2.ISS).
        func syndrome(op0: UInt64, op1: UInt64, crn: UInt64, crm: UInt64, op2: UInt64, rt: UInt64, read: Bool)
            -> UInt64
        {
            0x18 << 26 | 1 << 25 | op0 << 20 | op2 << 17 | op1 << 14 | crn << 10 | rt << 5 | crm << 1 | (read ? 1 : 0)
        }

        #expect(
            VirtualCPU.trappedRegister(syndrome: syndrome(op0: 3, op1: 3, crn: 9, crm: 13, op2: 0, rt: 3, read: true))
                == "Trapped MRS S3_3_C9_C13_0", "PMCCNTR_EL0 into x3")
        #expect(
            VirtualCPU.trappedRegister(syndrome: syndrome(op0: 3, op1: 3, crn: 9, crm: 12, op2: 0, rt: 0, read: false))
                == "Trapped MSR S3_3_C9_C12_0", "PMCR_EL0")
        #expect(
            VirtualCPU.trappedRegister(syndrome: syndrome(op0: 2, op1: 0, crn: 1, crm: 1, op2: 4, rt: 1, read: true))
                == "Trapped MRS S2_0_C1_C1_4", "OSLSR_EL1, which Windows reads at boot")
    }

    // ADR-0193: Windows' restart with a process still writing a blob the driver's reset dropped.
    @Test func routesDataAbortsInTheGPUsRegionToItsScratchPage() throws {
        // A machine of 8 GiB, whose high window starts at 16 GiB, where Windows placed BAR 2.
        let window = MemoryMap.highPCIMemory(memorySize: 8 << 30)
        let space = RecordedAddressSpace()
        let region = HostVisibleRegion(window: window, space: space.space)
        region.place(at: window.lowerBound)
        // EC 0x24 with IL, WnR and a level 2 translation fault, without ISV; and the same with ISV.
        let store: UInt64 = 0x9200_0046
        let decoded = store | 1 << 24

        #expect(
            try VirtualCPU.route(dataAbort: store, at: 0x4_03E1_3C24, hostVisible: region)
                == .again(.scratch(isFirst: true)))
        #expect(space.takeCalls() == [.map(address: 0x4_03E1_0000, length: 16384)])
        #expect(try VirtualCPU.route(dataAbort: 0x9200_0047, at: 0x4_03E1_3C28, hostVisible: region) == .again(.mapped))
        #expect(
            try VirtualCPU.route(dataAbort: decoded, at: 0x4_04A1_21D8, hostVisible: region)
                == .again(.scratch(isFirst: false)))

        #expect(throws: HypervisorError.unhandledException(syndrome: store, address: 0x1000_0000)) {
            try VirtualCPU.route(dataAbort: store, at: 0x1000_0000, hostVisible: region)
        }
        #expect(throws: HypervisorError.unhandledException(syndrome: store, address: 0x4_03E1_3C24)) {
            try VirtualCPU.route(dataAbort: store, at: 0x4_03E1_3C24, hostVisible: nil)
        }
        #expect(try VirtualCPU.route(dataAbort: decoded, at: 0x0900_0000, hostVisible: region) == .device)
        let pastTheRegion = window.lowerBound + GPULimits.hostVisibleSize
        #expect(try VirtualCPU.route(dataAbort: decoded, at: pastTheRegion, hostVisible: region) == .device)
        // A permission fault (DFSC 0x0F) is no hole.
        #expect(throws: HypervisorError.unhandledException(syndrome: 0x9200_004F, address: 0x4_0500_0000)) {
            try VirtualCPU.route(dataAbort: 0x9200_004F, at: 0x4_0500_0000, hostVisible: region)
        }
        region.place(at: nil)
        region.withdraw(.conventionalReset)
        #expect(throws: HypervisorError.unhandledException(syndrome: store, address: 0x4_03E1_3C24)) {
            try VirtualCPU.route(dataAbort: store, at: 0x4_03E1_3C24, hostVisible: region)
        }
        #expect(region.scratchFaults == 2 && space.current.violations.isEmpty)
    }

    // ADR-0193: a Windows guest's 3D driver stopped and Windows' basic display wrote the framebuffer it was handed, BAR
    // 0's start, with a store pair (syndrome 0x92000045 at 0x500000000 in a 4 KiB VM).
    @Test func routesStorePairsOnBAR0sFramebufferToItsMemory() throws {
        let window = MemoryMap.highPCIMemory(memorySize: 8 << 30)
        let space = RecordedAddressSpace(page: 4096)
        let hostVisible = HostVisibleRegion(window: window, page: 4096, space: space.space)
        let framebuffer = AcceleratedVirtioGPU.framebuffer(window: window, page: 4096, space: space.space)
        let memory = try #require(AnonymousMemory(size: Int(framebuffer.size)))
        framebuffer.map(memory.bytes, at: 0, length: framebuffer.size) { _ in }
        let bar0: UInt64 = 0x5_0000_0000
        hostVisible.place(at: window.lowerBound)
        framebuffer.place(at: bar0)
        #expect(space.takeCalls() == [.map(address: bar0, length: AcceleratedVirtioGPU.barSize)])
        let storePair: UInt64 = 0x9200_0045
        func route(_ syndrome: UInt64, _ address: UInt64) throws -> VirtualCPU.DataAbort {
            try VirtualCPU.route(dataAbort: syndrome, at: address, hostVisible: hostVisible, framebuffer: framebuffer)
        }
        #expect(try route(storePair, bar0) == .again(.mapped, bar: 0), "a fault from before the map runs again")
        framebuffer.place(at: nil)
        #expect(try route(storePair, bar0 + 0x1008) == .again(.stale(isFirst: true), bar: 0))
        #expect(
            space.takeCalls() == [
                .unmap(address: bar0, length: framebuffer.size), .map(address: bar0 + 0x1000, length: 4096),
            ])
        framebuffer.place(at: bar0)
        // BAR 0's last page is memory too; the structures are another BAR's registers.
        let end = bar0 + AcceleratedVirtioGPU.barSize
        #expect(try route(storePair, end - 16) == .again(.mapped, bar: 0))
        #expect(try route(storePair | 1 << 24, end + 0x14) == .device)
        #expect(throws: HypervisorError.unhandledException(syndrome: storePair, address: end)) {
            try route(storePair, end)
        }
        #expect(try route(storePair, window.lowerBound + 0x2000) == .again(.scratch(isFirst: true)))
        #expect(space.current.violations.isEmpty)
    }

    // ADR-0193: a Windows restart turned BAR 2's decoding off 14 ms after a scratch page, then wrote the page again.
    @Test func routesStaleAccessesToBAR2sLastPlaceWhileItDoesNotDecode() throws {
        let window = MemoryMap.highPCIMemory(memorySize: 8 << 30)
        let space = RecordedAddressSpace()
        let region = HostVisibleRegion(window: window, space: space.space)
        region.place(at: window.lowerBound)
        let store: UInt64 = 0x9200_0046
        #expect(
            try VirtualCPU.route(dataAbort: 0x9389_0046, at: 0x4_0FD5_4030, hostVisible: region)
                == .again(.scratch(isFirst: true)))
        region.place(at: nil)
        #expect(
            try VirtualCPU.route(dataAbort: store, at: 0x4_0FD5_40CC, hostVisible: region)
                == .again(.stale(isFirst: false)))
        #expect(
            space.takeCalls() == [
                .map(address: 0x4_0FD5_4000, length: 16384), .unmap(address: 0x4_0FD5_4000, length: 16384),
                .map(address: 0x4_0FD5_4000, length: 16384),
            ])
        for address: UInt64 in [0x5_0000_0000, 0x3_FFFF_FFFC, 0x1000_0000] {
            #expect(throws: HypervisorError.unhandledException(syndrome: store, address: address), "\(address)") {
                try VirtualCPU.route(dataAbort: store, at: address, hostVisible: region)
            }
        }
        region.barsWillDecode([(0x4_02D3_8000, 16384)])
        #expect(throws: HypervisorError.unhandledException(syndrome: store, address: 0x4_02D3_80CC)) {
            try VirtualCPU.route(dataAbort: store, at: 0x4_02D3_80CC, hostVisible: region)
        }
        #expect(region.scratchFaults == 2 && region.staleFaults == 1)
        #expect(space.current.mapped.isEmpty && space.current.violations.isEmpty)
    }
}

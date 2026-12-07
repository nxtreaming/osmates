import Foundation
import OSMatesDomain

// The worker's own footprint against its machine's budget, paused included (ADR-0149).
struct RunnerMemory {
    var watch = MemoryWatch()
    var latest: MachineMemory?
    var reads: Task<Void, Never>?
}

extension VirtualMachineRunner {
    // At once, then every `memoryInterval` of the runner's clock, which leaves the Mac's sleep out.
    func startMemoryWatch() {
        guard let processMemory, memoryWatch.reads == nil, let spec = assignment?.spec else { return }
        let every = timing.memoryInterval
        memoryWatch.reads = Task { [weak self, clock = timing.clock] in
            while !Task.isCancelled {
                guard await self?.takeMemoryRead(processMemory.footprint(), of: spec) != nil else { return }
                try? await clock.sleep(for: every)
            }
        }
    }

    func stopMemoryWatch() {
        memoryWatch.reads?.cancel()
        memoryWatch.reads = nil
        memoryWatch.latest = nil
    }

    // The allowance is read each time, so that a Debug worker's test default takes effect while it runs.
    private func takeMemoryRead(_ read: ProcessFootprint?, of spec: VirtualMachineSpec) async {
        guard memoryWatch.reads != nil else { return }
        let budget = MemoryBudget(for: spec, allowance: memoryAllowance())
        let change = memoryWatch.watch.take(read?.current, budget: budget.bytes)
        guard let read else { return }
        let memory = MachineMemory(
            footprint: read.current, peak: max(read.peak, read.current), budget: budget,
            isOverBudget: memoryWatch.watch.isOver)
        memoryWatch.latest = memory
        switch change {
        case .over:
            log("The worker's footprint stayed over its budget: \(memory.eventText).")
            await record(.memoryOverBudget(memory))
        case .within:
            log("The worker's footprint came back: \(memory.eventText).")
            await record(.memoryWithinBudget(memory))
        case nil:
            break
        }
    }

    // A restarted osmatesd starts without the notice, so it hears the warning again.
    func recordMemoryAgain() async {
        guard memoryWatch.watch.isOver, let latest = memoryWatch.latest else { return }
        await record(.memoryOverBudget(latest))
    }

    public func memory() async throws -> MachineMemory? {
        memoryWatch.latest
    }
}

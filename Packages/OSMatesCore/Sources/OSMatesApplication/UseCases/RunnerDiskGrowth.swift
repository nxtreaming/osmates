import Foundation
import OSMatesDomain

// One call at a time, off the event loop; only a guest that says not yet is asked again in the run (ADR-0088).
extension VirtualMachineRunner {
    func startPartitionGrowth() {
        guard let expected = assignment?.spec.partitionGrowth, !partitionGrowthSettled, partitionGrowing == nil,
            let agent = readyAgent()
        else { return }
        partitionGrowing = Task { [weak self] in
            await self?.growPartition(expecting: expected, with: agent)
        }
    }

    private func growPartition(expecting expected: UInt64, with agent: any GuestAgent) async {
        let started = ContinuousClock.now
        let outcome: PartitionGrowthOutcome
        do {
            let report = try await agent.growDisk(to: expected)
            outcome = PartitionGrowth.judge(report, expected: expected)
            let recovery = report.recovery.map {
                ", Windows' recovery partition \($0.size) bytes and \($0.enabled ? "on" : "off")"
            }
            log(
                "The guest answered the disk growth to \(expected) bytes in \(ContinuousClock.now - started): "
                    + "\(report.result.rawValue), \(report.volume) \(report.volumeSize) of \(report.partitionSize) "
                    + "bytes on a disk of \(report.diskSize), \(report.spaceAfter) unused after it" + (recovery ?? "")
                    + (report.reason.map { ": \($0)" } ?? "") + ".")
        } catch ServiceError.guestRequestFailed(let reason) {
            // The agent answered with an error of its own: a failure that counts, not a guest that is not ready.
            outcome = .toolFailed(GuestText.capped(reason))
            log("The guest agent failed the disk growth in \(ContinuousClock.now - started): \(reason)")
        } catch {
            outcome = .waiting("the guest agent did not answer: \(error)")
            log("The guest did not answer the disk growth within \(ContinuousClock.now - started): \(error)")
        }
        partitionGrowing = nil
        let retrying: Bool
        switch outcome {
        case .waiting:
            retrying = true
        case .toolFailed:
            partitionGrowthSettled = true
            retrying = true
        case .grown, .failed:
            partitionGrowthSettled = true
            retrying = false
        }
        await record(outcome.event(retrying: retrying))
    }
}

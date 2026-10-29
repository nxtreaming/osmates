import Foundation
import OSMatesDomain
import Testing

// The paused state and why a machine is in it (ADR-0046, ADR-0048, ADR-0051).
@Suite struct VirtualMachineStateTests {
    @Test func pausedIsNotFinal() {
        #expect(!VirtualMachineState.paused.isFinal)
    }

    @Test func pauseReasonsDescribeThemselves() {
        #expect(PauseReason.person.description == "the person paused it")
        #expect(
            PauseReason.volumeFull(path: "/v/d.img").description
                == "the volume holding /v/d.img is full; the machine continues once there is room")
        #expect(PauseReason.volumeFull(path: "/v/d.img").cause == "the volume holding /v/d.img is full")
        let tpm = PauseReason.tpmStateUnsaved(path: "/v/tpm/tpm2-00.permall", reason: "Permission denied")
        #expect(tpm.cause == "the TPM cannot save its state to /v/tpm/tpm2-00.permall: Permission denied")
        #expect(tpm.description == tpm.cause + "; the machine continues once it can")
    }

    // ADR-0073.
    @Test func aPauseForRoomSaysWhenItContinues() {
        let reason = PauseReason.volumeLow(path: "/v/disk.img", resumesAt: 6 << 30)
        #expect(reason.cause == "the volume holding /v/disk.img is nearly full")
        let size = UInt64(6 << 30).formatted(.byteCount(style: .file))
        #expect(
            reason.description
                == "the volume holding /v/disk.img is nearly full; the machine continues once it has \(size) free, "
                + "not counting purgeable space")
    }

    @Test func letsTheGuestShutDownWhenItCanAnswer() {
        #expect(PauseReason.person.letsTheGuestShutDown)
        #expect(PauseReason.volumeLow(path: "/v/disk.img", resumesAt: 6 << 30).letsTheGuestShutDown)
        #expect(!PauseReason.volumeFull(path: "/v/disk.img").letsTheGuestShutDown)
        #expect(!PauseReason.tpmStateUnsaved(path: "/v/tpm", reason: "Permission denied").letsTheGuestShutDown)
        #expect(PauseReason.hostAsleep.letsTheGuestShutDown, "once the Mac is awake")
    }

    @Test func thePersonsPauseAndTheMacsSleepKeepAWaitForTheGuest() {
        #expect(!PauseReason.person.refusesWaitsForTheGuest)
        #expect(!PauseReason.hostAsleep.refusesWaitsForTheGuest)
        #expect(PauseReason.volumeLow(path: "/v/disk.img", resumesAt: 6 << 30).refusesWaitsForTheGuest)
        #expect(PauseReason.volumeFull(path: "/v/disk.img").refusesWaitsForTheGuest)
        #expect(PauseReason.tpmStateUnsaved(path: "/v/tpm", reason: "Permission denied").refusesWaitsForTheGuest)
    }

    @Test func personCanLiftThePersonsPauseAndTheMacsSleep() {
        #expect(PauseReason.person.personCanLift)
        #expect(PauseReason.hostAsleep.personCanLift)
        #expect(!PauseReason.volumeFull(path: "/v/disk.img").personCanLift)
        #expect(!PauseReason.volumeLow(path: "/v/disk.img", resumesAt: 6 << 30).personCanLift)
        #expect(!PauseReason.tpmStateUnsaved(path: "/v/tpm", reason: "Permission denied").personCanLift)
    }

    @Test func whetherTheWorkerCanSuspendCrossesProcesses() throws {
        let status = VirtualMachineStatus(id: VirtualMachineID(), name: "dev", state: .running, canSuspend: true)
        let decoded = try JSONDecoder().decode(VirtualMachineStatus.self, from: JSONEncoder().encode(status))
        #expect(decoded.canSuspend)
        #expect(!VirtualMachineStatus(id: VirtualMachineID(), name: "dev", state: .running).canSuspend)
    }

    @Test func aPauseForRoomCrossesProcesses() throws {
        let status = VirtualMachineStatus(
            id: VirtualMachineID(), name: "dev", state: .paused,
            pauseReason: .volumeLow(path: "/v/disk.img", resumesAt: 6 << 30))
        let decoded = try JSONDecoder().decode(VirtualMachineStatus.self, from: JSONEncoder().encode(status))
        #expect(decoded.pauseReason == status.pauseReason)
    }

    @Test func saysTheMacIsAsleep() {
        #expect(PauseReason.hostAsleep.description == "the Mac is asleep; the machine continues once the Mac is awake")
        let running = [VirtualMachineState.starting, .running, .stopping].filter { $0.runsTheGuest }
        let held = [VirtualMachineState.paused, .stopped, .failed, .suspended].filter { $0.runsTheGuest }
        #expect(running.count == 3 && held.isEmpty)
    }
}

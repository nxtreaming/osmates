import OSMatesDomain
import Testing

// The paused state and why a machine is in it (ADR-0046, ADR-0048).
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
    }
}

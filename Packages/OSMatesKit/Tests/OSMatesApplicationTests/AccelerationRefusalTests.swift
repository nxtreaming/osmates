import OSMatesApplication
import OSMatesDomain
import Testing

// A run with 3D acceleration saves no memory; a suspend and a memory snapshot say why and what to do (ADR-0157).
@Suite struct AccelerationRefusalTests {
    @Test func aSuspendAndAMemorySnapshotSayWhy() {
        #expect(
            ServiceError.cannotSuspend("desk", reason: AcceleratedGraphics.memoryNotSaved).description
                == "desk cannot be suspended: 3D acceleration is on, and the GPU's state is not saved; turn 3D "
                + "acceleration off to save its memory.")
        #expect(
            ServiceError.memoryNotSaved("desk", reason: AcceleratedGraphics.memoryNotSaved).description
                == "desk's memory cannot be saved: 3D acceleration is on, and the GPU's state is not saved; turn 3D "
                + "acceleration off to save its memory. A snapshot without memory can be taken.")
    }
}

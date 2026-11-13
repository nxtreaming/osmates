import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesMCP

// `vm set`, `vm info` and `vm_info` say what HDR gives, and that the guest's driver draws none of it yet (ADR-0206).
@Suite struct VirtualMachineToolboxHighDynamicRangeTests {
    @Test func saysWhatHDRGivesAndWhatTheGuestDraws() {
        #expect(
            VirtualMachineToolbox.describe(highDynamicRange: true, guestDrawsNone: true, fromNextStart: true)
                == "HDR: on from the machine's next start; the EDID says HDR10, and a 3D scanout of 16-bit "
                + "floating point shows in EDR. The guest's display driver draws no HDR yet, so it stays SDR.")
        #expect(
            VirtualMachineToolbox.describe(highDynamicRange: true, guestDrawsNone: false)
                == "HDR: on; the EDID says HDR10, and a 3D scanout of 16-bit floating point shows in EDR.")
        #expect(
            VirtualMachineToolbox.describe(highDynamicRange: false, guestDrawsNone: false, fromNextStart: true)
                == "HDR: off from the machine's next start.")
    }
}

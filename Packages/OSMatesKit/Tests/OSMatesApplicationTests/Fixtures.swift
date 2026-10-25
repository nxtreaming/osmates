import Foundation
import OSMatesDomain

enum Fixtures {
    static func spec(
        name: String = "alpine",
        network: NetworkAttachment? = .nat(macAddress: .randomLocallyAdministered())
    ) -> VirtualMachineSpec {
        VirtualMachineSpec(
            name: name,
            cpuCount: 1,
            memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/guest/Image"), commandLine: "console=hvc0")),
            network: network
        )
    }

    static func sharedNetworkSpec(name: String = "alpine") -> VirtualMachineSpec {
        spec(
            name: name,
            network: .vmnet(
                network: NetworkSpec(name: "lab"), ownership: .daemon, macAddress: .randomLocallyAdministered())
        )
    }
}

extension InputCaller {
    // A client's session, as osmatesd names it.
    static let agent = InputCaller.client(UUID())
}

struct TestFailure: Error, CustomStringConvertible {
    var description = "simulated failure"
}

extension MachineHardware {
    static let test = MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil)
}

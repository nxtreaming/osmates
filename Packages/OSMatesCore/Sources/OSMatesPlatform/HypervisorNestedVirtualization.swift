import Hypervisor
import OSMatesApplication

// Whether Hypervisor.framework gives a VM EL2 on this Mac, which needs no hypervisor entitlement to ask (ADR-0205).
public struct HypervisorNestedVirtualization: NestedVirtualizationSupport {
    public init() {}

    public var isSupported: Bool {
        var supported = false
        return hv_vm_config_get_el2_supported(&supported) == HV_SUCCESS && supported
    }
}

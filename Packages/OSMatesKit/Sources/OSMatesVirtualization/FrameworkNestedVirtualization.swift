import OSMatesApplication
import Virtualization

struct FrameworkNestedVirtualization: NestedVirtualizationSupport {
    var isSupported: Bool {
        VZGenericPlatformConfiguration.isNestedVirtualizationSupported
    }
}

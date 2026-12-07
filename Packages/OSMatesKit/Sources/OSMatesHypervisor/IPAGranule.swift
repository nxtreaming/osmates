import Hypervisor

// The page of Hypervisor.framework's stage 2, which maps the guest's addresses: the Mac's 16 KiB, or 4 KiB where the
// accelerated GPU has the host-visible region and the guest's 3D driver places the GPU's memory on its own 4 KiB pages
// (ADR-0193).
enum IPAGranule: Equatable, Sendable, CustomStringConvertible {
    case fourKiB
    case sixteenKiB

    var bytes: UInt64 {
        switch self {
        case .fourKiB: 4096
        case .sixteenKiB: 16384
        }
    }

    var framework: hv_ipa_granule_t {
        switch self {
        case .fourKiB: HV_IPA_GRANULE_4KB
        case .sixteenKiB: HV_IPA_GRANULE_16KB
        }
    }

    var description: String { "\(bytes >> 10) KiB" }
}

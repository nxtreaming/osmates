#if DEBUG
    import Foundation

    // 3D on a Windows clone, for a test-signed driver, compiled out of Release (ADR-0193, amendment of 2026-11-14).
    public enum DeveloperAcceleratedGraphics {
        // What `vm set`, `vm info` and `vm_info` say of it: Windows has no 3D driver of OSMates' own yet.
        public static let description =
            "3D acceleration: on, the accelerated GPU for a test-signed 3D driver, in Debug builds only; the machine "
            + "can't be suspended or keep its memory in a snapshot."

        // Any other machine keeps the Release build's refusal.
        public static func isSwitch(_ change: MachineSettingChange, for machine: some ConfiguredMachine) -> Bool {
            guard case .acceleratedGraphics = change else { return false }
            return takes(machine) && !machine.isTemplate
        }

        // A template made of such a clone takes it too, for its own clones.
        public static func takes(_ machine: some ConfiguredMachine) -> Bool {
            machine.operatingSystem == .windows && machine.engine == .hypervisor && machine.display != nil
                && machine.origin != nil
        }

        // A spec names no origin: a library machine's spec has the setting only where `takes` held for it.
        public static func takes(_ spec: VirtualMachineSpec) -> Bool {
            spec.guestSystem == .windows && spec.boot.engine == .hypervisor && spec.display != nil
        }
    }
#endif

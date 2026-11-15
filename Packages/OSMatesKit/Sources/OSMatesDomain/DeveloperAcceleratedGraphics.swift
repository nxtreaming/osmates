#if DEBUG
    import Foundation

    // 3D on a Windows clone, for a test-signed driver, compiled out of Release (ADR-0193, amendment of 2026-11-14).
    public enum DeveloperAcceleratedGraphics {
        // What `vm set`, `vm info` and `vm_info` say of it: Windows has no 3D driver of OSMates' own yet.
        public static let description =
            "3D acceleration: on, the accelerated GPU for a test-signed 3D driver, in Debug builds only; the machine "
            + "can't be suspended or keep its memory in a snapshot."

        // What `vm info` and `vm_info` say in its place on a Mac whose GPU would skew the guest's surfaces, where the
        // engine keeps the 2D GPU.
        public static func refusalDescription(_ refusal: AcceleratedGraphicsError) -> String {
            "3D acceleration: on, but the machine starts on the 2D GPU here. \(refusal)"
        }

        // Any other machine keeps the Release build's refusal.
        public static func isSwitch(_ change: MachineSettingChange, for machine: some ConfiguredMachine) -> Bool {
            guard case .acceleratedGraphics = change else { return false }
            return takes(machine) && !machine.isTemplate
        }

        // In place of the setting's own check: turning it on needs this Mac's GPU to draw the guest's surfaces, and
        // turning it off is always taken.
        public static func check(_ change: MachineSettingChange, limits: ResourceLimits?) throws {
            guard case .acceleratedGraphics(true) = change, let refusal = limits?.windowsAcceleratedGraphicsRefusal
            else { return }
            throw refusal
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
